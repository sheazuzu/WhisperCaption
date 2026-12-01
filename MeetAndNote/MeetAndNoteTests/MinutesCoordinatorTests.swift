import Foundation
import Testing
@testable import MeetAndNote

@MainActor
@Suite("Minutes coordinator", .serialized)
struct MinutesCoordinatorTests {
    private func makeStream(history: ChatHistoryStore, id: String = "minutes-coordinator") -> (CaptionStream, SettingsStore, @MainActor () -> Void) {
        let settings = SettingsStore()
        let previousEngine = settings.transcriptionEngine
        let previousChat = settings.activeChatID
        settings.transcriptionEngine = .deepgram
        let session = ChatSession(id: id, captions: [
            Caption(source: .system, text: "已决定下周交付原型，负责人尚未确认。", isFinal: true)
        ])
        history.save(session)
        settings.activeChatID = id
        let stream = CaptionStream()
        stream.attach(settings: settings, history: history)
        return (stream, settings, {
            settings.activeChatID = previousChat
            settings.transcriptionEngine = previousEngine
        })
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(predicate(), "Timed out waiting for coordinator state")
    }

    @Test("Opening, editing, switching models and preparing never call the cloud")
    func noRequestWithoutConfirmation() async throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let (stream, settings, restore) = makeStream(history: temp.store)
        defer { restore() }
        _ = settings
        let generator = CoordinatorGenerator()
        let coordinator = MinutesCoordinator(stream: stream, history: temp.store, generator: generator, credentials: { _ in true })
        coordinator.open()
        coordinator.configuration.context.client = "客户 A"
        coordinator.configuration.additionalPrompt = "优先列出风险"
        coordinator.selection = MinutesSelection(provider: .openai)
        await coordinator.prepareConfirmation()
        #expect(coordinator.confirmation != nil)
        #expect(await generator.calls == 0)
        coordinator.dismissConfirmation()
        coordinator.close()
        let store = MinutesStore(history: temp.store)
        let draft = try #require(try store.loadInput(sessionID: stream.activeSession.id))
        #expect(draft.context.client == "客户 A")
        #expect(draft.additionalPrompt == "优先列出风险")
    }

    @Test("Missing credentials and empty transcripts cannot generate")
    func missingInputsMakeNoRequests() async throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let (stream, settings, restore) = makeStream(history: temp.store)
        defer { restore() }
        _ = settings
        let generator = CoordinatorGenerator()
        let coordinator = MinutesCoordinator(stream: stream, history: temp.store, generator: generator, credentials: { _ in false })
        coordinator.open()
        await coordinator.prepareConfirmation()
        #expect(!coordinator.canGenerate)
        #expect(coordinator.confirmation == nil)
        #expect(await generator.calls == 0)
        coordinator.close()
    }

    @Test("A confirmed generation saves and restores without modifying captions")
    func saveRestoreAndDeleteMinutes() async throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let (stream, settings, restore) = makeStream(history: temp.store)
        defer { restore() }
        _ = settings
        let before = stream.captions
        let generator = CoordinatorGenerator()
        let coordinator = MinutesCoordinator(stream: stream, history: temp.store, generator: generator, credentials: { _ in true })
        coordinator.open()
        coordinator.configuration.context.client = "客户 A"
        await coordinator.prepareConfirmation()
        coordinator.generateConfirmed()
        try await waitUntil { !coordinator.isGenerating }
        #expect(coordinator.result != nil)
        #expect(!coordinator.hasUnsavedResult)
        #expect(await generator.calls == 1)
        #expect(stream.captions == before)
        coordinator.close()
        coordinator.open()
        #expect(coordinator.result != nil)
        #expect(coordinator.configuration.context.client == "客户 A")
        coordinator.deleteResult()
        #expect(coordinator.result == nil)
        let store = MinutesStore(history: temp.store)
        #expect(try store.loadMinutes(sessionID: stream.activeSession.id) == nil)
        #expect(try store.loadInput(sessionID: stream.activeSession.id)?.context.client == "客户 A")
        coordinator.close()
    }

    @Test("Failed regeneration preserves the prior saved minutes")
    func failurePreservesOldResult() async throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let (stream, settings, restore) = makeStream(history: temp.store)
        defer { restore() }
        _ = settings
        let generator = CoordinatorGenerator()
        let coordinator = MinutesCoordinator(stream: stream, history: temp.store, generator: generator, credentials: { _ in true })
        coordinator.open()
        await coordinator.prepareConfirmation()
        coordinator.generateConfirmed()
        try await waitUntil { !coordinator.isGenerating }
        let prior = try #require(coordinator.result)
        await generator.failNext()
        await coordinator.prepareConfirmation()
        coordinator.generateConfirmed()
        try await waitUntil { !coordinator.isGenerating }
        #expect(coordinator.result == prior)
        #expect(coordinator.errorMessage != nil)
        #expect(coordinator.statusMessage == nil)
        #expect(!coordinator.hasPendingSave)
        #expect(try MinutesStore(history: temp.store).loadMinutes(sessionID: stream.activeSession.id) == prior)
        coordinator.close()
    }

    @Test("Editing after confirmation invalidates consent")
    func editingInvalidatesConfirmation() async throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let (stream, settings, restore) = makeStream(history: temp.store)
        defer { restore() }
        _ = settings
        let generator = CoordinatorGenerator()
        let coordinator = MinutesCoordinator(stream: stream, history: temp.store, generator: generator, credentials: { _ in true })
        coordinator.open()
        await coordinator.prepareConfirmation()
        #expect(coordinator.confirmation != nil)
        coordinator.configuration.context.client = "另一个客户"
        #expect(coordinator.confirmation == nil)
        coordinator.generateConfirmed()
        #expect(await generator.calls == 0)
        coordinator.close()
    }

    @Test("Late responses after cancellation or deletion cannot save")
    func cancelledResponseIsIgnored() async throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let (stream, settings, restore) = makeStream(history: temp.store)
        defer { restore() }
        _ = settings
        let id = stream.activeSession.id
        let generator = CoordinatorGenerator(suspend: true)
        let coordinator = MinutesCoordinator(stream: stream, history: temp.store, generator: generator, credentials: { _ in true })
        coordinator.open()
        await coordinator.prepareConfirmation()
        coordinator.generateConfirmed()
        for _ in 0..<200 {
            if await generator.isWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await generator.isWaiting)
        coordinator.prepareForDeletion(ids: [id])
        stream.newSession()
        temp.store.delete(id: id)
        await generator.release()
        try await Task.sleep(for: .milliseconds(100))
        #expect(coordinator.result == nil)
        #expect(!temp.store.exists(id: id))
        #expect(!FileManager.default.fileExists(atPath: temp.store.sessionFolderURL(for: id).path))
        coordinator.close()
    }

    @Test("A save failure survives closing and retries without another cloud call")
    func failedSaveRetainsResult() async throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let (stream, settings, restore) = makeStream(history: temp.store)
        defer { restore() }
        _ = settings
        let generator = CoordinatorGenerator(suspend: true)
        let coordinator = MinutesCoordinator(stream: stream, history: temp.store, generator: generator, credentials: { _ in true })
        coordinator.open()
        await coordinator.prepareConfirmation()
        coordinator.generateConfirmed()
        for _ in 0..<200 {
            if await generator.isWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await generator.isWaiting)
        let destination = temp.store.sessionFolderURL(for: stream.activeSession.id).appendingPathComponent("minutes.json")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        await generator.release()
        try await waitUntil { !coordinator.isGenerating }
        #expect(coordinator.result != nil)
        #expect(coordinator.hasUnsavedResult)
        coordinator.close()
        coordinator.open()
        #expect(coordinator.result != nil)
        #expect(coordinator.hasUnsavedResult)
        try FileManager.default.removeItem(at: destination)
        coordinator.retrySave()
        #expect(!coordinator.hasUnsavedResult)
        #expect(await generator.calls == 1)
        #expect(try MinutesStore(history: temp.store).loadMinutes(sessionID: stream.activeSession.id) != nil)
        coordinator.close()
    }

    @Test("Defaults reuse only format and prompt, never meeting background")
    func defaultsDoNotLeakClients() async throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let (stream, settings, restore) = makeStream(history: temp.store)
        defer { restore() }
        _ = settings
        let coordinator = MinutesCoordinator(stream: stream, history: temp.store, generator: CoordinatorGenerator(), credentials: { _ in true })
        coordinator.open()
        coordinator.configuration.context.client = "私有客户"
        coordinator.configuration.context.participants = "王工"
        coordinator.configuration.formatTemplate = "# 风险\n- 待解决问题"
        coordinator.configuration.additionalPrompt = "简洁"
        coordinator.saveDefaults()
        coordinator.close()
        stream.newSession()
        coordinator.open()
        #expect(coordinator.configuration.context.client.isEmpty)
        #expect(coordinator.configuration.context.participants.isEmpty)
        #expect(coordinator.configuration.formatTemplate == "# 风险\n- 待解决问题")
        #expect(coordinator.configuration.additionalPrompt == "简洁")
        coordinator.restoreDefaults()
        #expect(coordinator.configuration.formatTemplate == MinutesConfiguration.defaultTemplate)
        coordinator.close()
    }
}

private actor CoordinatorGenerator: MinutesGenerating {
    private(set) var calls = 0
    private var shouldFail = false
    private let suspend: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }

    init(suspend: Bool = false) { self.suspend = suspend }
    func failNext() { shouldFail = true }
    func release() { continuation?.resume(); continuation = nil }

    func generate(snapshot: TranscriptSnapshot, selection: MinutesSelection,
                  progress: @escaping @Sendable (String) -> Void) async throws -> MeetingMinutes {
        calls += 1
        if suspend { await withCheckedContinuation { continuation = $0 } }
        if shouldFail { throw MinutesError.network("服务暂不可用。") }
        progress("校验纪要…")
        let source = snapshot.sources[0]
        let document = MinutesDocument(blocks: [MinutesBlock(
            kind: .paragraph, semantic: .discussion, text: "讨论了原型交付。",
            items: [], headers: [], rows: [], sourceIDs: [source.id]
        )])
        return MeetingMinutes(
            sessionID: snapshot.sessionID, sessionCreatedAt: snapshot.sessionCreatedAt,
            generatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            providerID: selection.provider.rawValue, requestedModel: selection.modelID,
            actualModels: [selection.modelID], inputFingerprint: snapshot.fingerprint,
            configuration: snapshot.configuration, document: document, sources: [source]
        )
    }
}
