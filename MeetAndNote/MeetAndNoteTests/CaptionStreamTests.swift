import Foundation
import Testing
@testable import MeetAndNote

/// Wiring tests for `CaptionStream`. These exercise the persistence
/// surface that doesn't touch CoreAudio or the cloud engines — i.e. the
/// public methods that mutate captions and the history bridge that
/// flushes those mutations to disk.
///
/// What we cannot cover here:
///   * `start()` / `stop()` lifecycle — touches CoreAudio (mic capture)
///     and ScreenCaptureKit (system capture); both prompt for permissions
///     and require real hardware. Those paths are covered by the
///     UI/smoke tests instead.
///   * Engine pump tasks — engines are constructed inline inside
///     `start()`, so wiring them to a mock requires either start-time
///     factory injection (a refactor we deliberately skipped) or running
///     real engines. Engines are tested in isolation in
///     `DeepgramEngineTests` / `ElevenLabsEngineTests`.
///
/// Everything else — applyCaption, deleteCaption, setTranslation /
/// clearTranslation, newSession, activate, flushNow, attach() bootstrap,
/// the willTerminate observer — is reachable without entering start().
@MainActor
@Suite("CaptionStream wiring")
struct CaptionStreamTests {

    // MARK: - Bootstrap

    @Test("attach with no prior chat id creates and saves a fresh session")
    func attachCreatesFreshSession() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let settings = SettingsStore()
        settings.activeChatID = nil  // explicit no-op so test-run leakage from a previous test is harmless

        let stream = CaptionStream()
        stream.attach(settings: settings, history: temp.store)

        // A fresh session id should now be live in both the stream and
        // settings, and on disk the picker should see one entry.
        #expect(stream.activeSession.captions.isEmpty)
        #expect(settings.activeChatID == stream.activeSession.id)
        #expect(temp.store.index.contains(where: { $0.id == stream.activeSession.id }))
    }

    @Test("attach restores activeSession when settings point at an existing chat")
    func attachRestoresPriorSession() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }

        // Seed a session on disk.
        let priorID = "2026-01-01-10-00-00"
        var prior = ChatSession(id: priorID, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        prior.captions = [CaptionFixtures.caption(text: "loaded from disk")]
        temp.store.save(prior)

        let settings = SettingsStore()
        settings.activeChatID = priorID

        let stream = CaptionStream()
        stream.attach(settings: settings, history: temp.store)

        #expect(stream.activeSession.id == priorID)
        #expect(stream.captions.count == 1)
        #expect(stream.captions.first?.text == "loaded from disk")
    }

    @Test("attach falls back to a fresh session when the persisted chat was deleted")
    func attachHandlesStaleSessionID() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }

        let settings = SettingsStore()
        settings.activeChatID = "nonexistent-2025-01-01-00-00-00"

        let stream = CaptionStream()
        stream.attach(settings: settings, history: temp.store)

        // It should have minted a new id, NOT preserved the dangling one.
        #expect(stream.activeSession.id != "nonexistent-2025-01-01-00-00-00")
        #expect(settings.activeChatID == stream.activeSession.id)
    }

    @Test("attach with a dangling pointer resumes the most recent real session instead of minting a new one")
    func attachDanglingPointerFallsBackToLatest() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }

        // A real session exists on disk, but the pointer references a
        // session that never reached disk (previous run died between
        // publishing the pointer and saving).
        let priorID = "2026-01-03-08-00-00"
        var prior = ChatSession(id: priorID, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        prior.captions = [CaptionFixtures.caption(text: "resume me")]
        temp.store.save(prior)

        let settings = SettingsStore()
        settings.activeChatID = "2026-01-03-09-99-99"

        let stream = CaptionStream()
        stream.attach(settings: settings, history: temp.store)

        // The most recent REAL session is resumed — not a fresh empty one.
        #expect(stream.activeSession.id == priorID)
        #expect(stream.captions.first?.text == "resume me")
        #expect(settings.activeChatID == priorID)
    }

    // MARK: - Persistence wiring

    private func legacyScreenshotSession(in history: ChatHistoryStore, id: String, pngData: Data) throws -> ChatSession {
        let filename = "legacy-screenshot.png"
        let imagesFolder = history.imagesFolderURL(for: id)
        try FileManager.default.createDirectory(at: imagesFolder, withIntermediateDirectories: true)
        try pngData.write(to: imagesFolder.appendingPathComponent(filename), options: .atomic)
        let session = ChatSession(id: id, captions: [
            Caption(source: .system, text: "Snapshot · legacy", isFinal: true, imageFilename: filename)
        ])
        history.save(session)
        return session
    }

    @Test("attach restores a legacy screenshot with readable full-size and thumbnail images")
    func attachRestoresLegacyScreenshot() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let png = CaptionFixtures.makeColoredPNG(side: 32)
        let prior = try legacyScreenshotSession(in: temp.store, id: "legacy-image", pngData: png)
        let settings = SettingsStore()
        let oldChat = settings.activeChatID
        defer { settings.activeChatID = oldChat }
        settings.activeChatID = prior.id
        let stream = CaptionStream()
        stream.attach(settings: settings, history: temp.store)

        #expect(stream.activeSession.id == prior.id)
        #expect(stream.captions.count == 1)
        let restored = try #require(stream.captions.first)
        let filename = try #require(restored.imageFilename)
        #expect(restored.id == prior.captions.first?.id)
        #expect(restored.text == "Snapshot · legacy")
        #expect(restored.source == .system)
        #expect(restored.isFinal)
        let imageStore = temp.store.imageStore(forSessionID: prior.id)
        #expect(try imageStore.load(filename: filename) == png)
        #expect(imageStore.loadImage(filename: filename) != nil)
        #expect(imageStore.loadThumbnail(filename: filename, maxPixels: 32) != nil)

        stream.flushNow()
        let reloaded = try #require(temp.store.load(id: prior.id))
        #expect(reloaded.captions.count == 1)
        #expect(reloaded.captions.first?.id == restored.id)
        #expect(reloaded.captions.first?.imageFilename == filename)
        #expect(try imageStore.load(filename: filename) == png)
    }

    @Test("deleteCaption removes restored legacy images only from the active session", arguments: [false, true])
    func deleteCaptionDropsLegacyImage(activateAfterAttach: Bool) throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let prior = try legacyScreenshotSession(in: temp.store, id: "legacy-image", pngData: CaptionFixtures.tinyPNG)
        let other = try legacyScreenshotSession(in: temp.store, id: "other-image", pngData: CaptionFixtures.tinyPNG)
        let settings = SettingsStore()
        let oldChat = settings.activeChatID
        defer { settings.activeChatID = oldChat }
        settings.activeChatID = activateAfterAttach ? other.id : prior.id
        let stream = CaptionStream()
        stream.attach(settings: settings, history: temp.store)
        if activateAfterAttach {
            stream.activate(sessionID: prior.id)
        }

        #expect(stream.activeSession.id == prior.id)
        let captionID = try #require(stream.captions.first?.id)
        let filename = try #require(stream.captions.first?.imageFilename)
        let pngURL = temp.store.imagesFolderURL(for: prior.id).appendingPathComponent(filename)
        let otherPNGURL = temp.store.imagesFolderURL(for: other.id).appendingPathComponent(filename)
        #expect(FileManager.default.fileExists(atPath: pngURL.path))
        #expect(FileManager.default.fileExists(atPath: otherPNGURL.path))

        stream.deleteCaption(captionID)
        stream.flushNow()

        #expect(stream.captions.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: pngURL.path))
        #expect(try Data(contentsOf: otherPNGURL) == CaptionFixtures.tinyPNG)
        let reloaded = try #require(temp.store.load(id: prior.id))
        #expect(reloaded.captions.isEmpty)
        #expect(temp.store.load(id: other.id)?.captions.count == 1)
    }

    @Test("a missing legacy PNG does not prevent restoring or deleting its caption")
    func missingLegacyImageRemainsDeletable() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let caption = Caption(source: .system, text: "Snapshot · missing", isFinal: true, imageFilename: "missing.png")
        let prior = ChatSession(id: "legacy-missing-image", captions: [caption])
        temp.store.save(prior)
        let settings = SettingsStore()
        let oldChat = settings.activeChatID
        defer { settings.activeChatID = oldChat }
        settings.activeChatID = prior.id
        let stream = CaptionStream()
        stream.attach(settings: settings, history: temp.store)

        #expect(stream.captions.first?.id == caption.id)
        #expect(stream.captions.first?.imageFilename == "missing.png")
        let imageStore = temp.store.imageStore(forSessionID: prior.id)
        #expect(imageStore.loadImage(filename: "missing.png") == nil)
        #expect(imageStore.loadThumbnail(filename: "missing.png") == nil)

        stream.deleteCaption(caption.id)
        stream.flushNow()

        #expect(stream.captions.isEmpty)
        let reloaded = try #require(temp.store.load(id: prior.id))
        #expect(reloaded.captions.isEmpty)
    }

    @Test("setTranslation mutates the caption in-place and persists")
    func setTranslationRoundtrips() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let stream = CaptionStream()
        stream.attach(settings: SettingsStore(), history: temp.store)

        stream.applyCaption(CaptionFixtures.caption(text: "snap"))
        let id = try #require(stream.captions.first?.id)

        let sourceText = try #require(stream.captions.first?.text)
        stream.setTranslation("привет мир", sourceText: sourceText, language: .ru, forCaptionID: id)
        stream.flushNow()

        #expect(stream.captions.first?.translation == "привет мир")
        #expect(stream.captions.first?.translationLanguage == .ru)

        let reloaded = try #require(temp.store.load(id: stream.activeSession.id))
        #expect(reloaded.captions.first?.translation == "привет мир")
        #expect(reloaded.captions.first?.translationLanguage == .ru)
    }

    @Test("clearTranslation wipes translation + language fields")
    func clearTranslation() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let stream = CaptionStream()
        stream.attach(settings: SettingsStore(), history: temp.store)

        stream.applyCaption(CaptionFixtures.caption(text: "x"))
        let id = try #require(stream.captions.first?.id)
        let sourceText = try #require(stream.captions.first?.text)
        stream.setTranslation("hi", sourceText: sourceText, language: .en, forCaptionID: id)
        stream.clearTranslation(forCaptionID: id)
        stream.flushNow()

        #expect(stream.captions.first?.translation == nil)
        #expect(stream.captions.first?.translationLanguage == nil)
    }

    @Test("setTranslation on a non-matching caption id is a silent no-op")
    func setTranslationUnknownIDNoop() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let stream = CaptionStream()
        stream.attach(settings: SettingsStore(), history: temp.store)
        stream.applyCaption(CaptionFixtures.caption(text: "x"))

        // Random UUID that doesn't match anything in the array.
        stream.setTranslation("...", sourceText: "x", language: .ru, forCaptionID: UUID())

        #expect(stream.captions.first?.translation == nil)
    }

    @Test("live translation remains visible as the source grows and persists its coverage")
    func liveTranslationCoverage() throws {
        let stream = CaptionStream()
        var cap = Caption(source: .system, text: "Hello everyone", language: .en)
        stream.applyCaption(cap)
        let snapshot = cap.text
        cap.text += " welcome"
        stream.applyCaption(cap)

        #expect(stream.setTranslation("大家好", sourceText: snapshot, language: .zh, forCaptionID: cap.id))
        #expect(stream.captions.first?.translation == "大家好")
        #expect(stream.captions.first?.isFinal == false)
        #expect(stream.captions.first?.translatedSourceText == snapshot)

        cap.text += " to the meeting"
        stream.applyCaption(cap)
        #expect(stream.captions.first?.translation == "大家好")
        let stored = try #require(stream.captions.first)
        let decoded = try JSONDecoder().decode(Caption.self, from: JSONEncoder().encode(stored))
        #expect(decoded.translatedSourceText == snapshot)
        #expect(decoded.translatedSourceText != decoded.text)

        stream.clearTranslation(forCaptionID: cap.id)
        #expect(stream.captions.first?.translatedSourceText == nil)
    }

    @Test("corrections and splits discard incompatible translations", arguments: ["Goodbye everyone", "Hello"])
    func incompatibleSourceRejectsTranslation(replacement: String) {
        let stream = CaptionStream()
        var cap = Caption(source: .system, text: "Hello everyone", language: .en)
        stream.applyCaption(cap)
        let snapshot = cap.text
        stream.setTranslation("大家好", sourceText: snapshot, language: .zh, forCaptionID: cap.id)
        cap.text = replacement
        cap.isFinal = true
        stream.applyCaption(cap)

        #expect(stream.captions.first?.translation == nil)
        #expect(stream.captions.first?.translatedSourceText == nil)
        #expect(!stream.setTranslation("大家好", sourceText: snapshot, language: .zh, forCaptionID: cap.id))
    }

    @Test("a shorter completed request cannot overwrite newer coverage")
    func translationCoverageNeverRegresses() {
        let stream = CaptionStream()
        let cap = Caption(source: .system, text: "Hello everyone welcome", language: .en)
        stream.applyCaption(cap)
        stream.setTranslation("大家好，欢迎", sourceText: cap.text, language: .zh, forCaptionID: cap.id)
        #expect(!stream.setTranslation("你好", sourceText: "Hello", language: .zh, forCaptionID: cap.id))
        #expect(stream.captions.first?.translatedSourceText == cap.text)
        #expect(stream.captions.first?.translation == "大家好，欢迎")
    }

    @Test("legacy captions without translation coverage still decode")
    func legacyTranslationDecodes() throws {
        let cap = Caption(source: .system, text: "Hello", language: .en, isFinal: true,
                          translation: "你好", translationLanguage: .zh)
        let data = try JSONEncoder().encode(cap)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "translatedSourceText")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(Caption.self, from: legacy)
        #expect(decoded.translation == "你好")
        #expect(decoded.translatedSourceText == nil)
    }

    @Test("unchanged partials are deduplicated and final text still needs full coverage")
    func translationQueueTracksCoverage() {
        let settings = SettingsStore()
        let oldEnabled = settings.translationEnabled
        let oldTarget = settings.translationTargetLanguage
        defer {
            settings.translationEnabled = oldEnabled
            settings.translationTargetLanguage = oldTarget
        }
        settings.translationEnabled = true
        settings.translationTargetLanguage = .zh
        let stream = CaptionStream()
        let translator = CaptionTranslator(stream: stream, settings: settings)
        var cap = Caption(source: .system, text: "Hello everyone", language: .en)
        stream.applyCaption(cap)
        #expect(translator.pending(for: .en).map(\.id) == [cap.id])
        stream.setTranslation("大家好", sourceText: cap.text, language: .zh, forCaptionID: cap.id)
        #expect(translator.pending(for: .en).isEmpty)

        cap.text += " welcome"
        cap.isFinal = true
        stream.applyCaption(cap)
        #expect(stream.captions.first?.translation == "大家好")
        #expect(translator.pending(for: .en).map(\.text) == [cap.text])
        stream.setTranslation("大家好，欢迎", sourceText: cap.text, language: .zh, forCaptionID: cap.id)
        #expect(translator.pending(for: .en).isEmpty)

        settings.translationTargetLanguage = .ja
        #expect(translator.pending(for: .en).map(\.id) == [cap.id])
    }

    @Test("the queue prioritizes live speech over historical captions")
    func translationQueuePrioritizesLiveSpeech() {
        let settings = SettingsStore()
        let oldEnabled = settings.translationEnabled
        let oldTarget = settings.translationTargetLanguage
        defer {
            settings.translationEnabled = oldEnabled
            settings.translationTargetLanguage = oldTarget
        }
        settings.translationEnabled = true
        settings.translationTargetLanguage = .zh
        let stream = CaptionStream()
        let translator = CaptionTranslator(stream: stream, settings: settings)
        let history = Caption(source: .system, text: "Earlier speech", language: .en, isFinal: true)
        let live = Caption(source: .system, text: "Current speech", language: .en)
        stream.applyCaption(history)
        stream.applyCaption(live)
        #expect(translator.pending(for: .en).map(\.id) == [live.id, history.id])
    }

    @Test("continuous partials display interim translation and coalesce to the latest snapshot", .timeLimit(.minutes(1)))
    func translationDuringContinuousSpeech() async throws {
        let settings = SettingsStore()
        let oldEnabled = settings.translationEnabled
        let oldTarget = settings.translationTargetLanguage
        defer {
            settings.translationEnabled = oldEnabled
            settings.translationTargetLanguage = oldTarget
        }
        settings.translationEnabled = true
        settings.translationTargetLanguage = .zh
        let stream = CaptionStream()
        let translator = CaptionTranslator(stream: stream, settings: settings)
        var cap = Caption(source: .system, text: "Hello everyone", language: .en)
        stream.applyCaption(cap)
        var requests: [String] = []
        let clock = ContinuousClock()
        var starts: [ContinuousClock.Instant] = []
        let task = Task { @MainActor in
            await translator.run(source: .en) { text in
                requests.append(text)
                starts.append(clock.now)
                if requests.count == 1 {
                    cap.text += " welcome"
                    stream.applyCaption(cap)
                    await Task.yield()
                    cap.text += " to the meeting"
                    stream.applyCaption(cap)
                    return "大家好"
                }
                if requests.count == 2 {
                    #expect(text == "Hello everyone welcome to the meeting")
                    #expect(stream.captions.first?.translation == "大家好")
                    #expect(stream.captions.first?.isFinal == false)
                    cap.text += " today"
                    cap.isFinal = true
                    stream.applyCaption(cap)
                    return "大家好，欢迎参加会议"
                }
                #expect(requests.count == 3)
                #expect(text == "Hello everyone welcome to the meeting today")
                #expect(stream.captions.first?.translation == "大家好，欢迎参加会议")
                return "大家好，欢迎参加今天的会议"
            }
        }
        defer { task.cancel() }
        let deadline = clock.now.advanced(by: .seconds(5))
        while stream.captions.first?.translation != "大家好，欢迎参加今天的会议", clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(stream.captions.first?.translation == "大家好，欢迎参加今天的会议")
        try await Task.sleep(for: .milliseconds(250))
        task.cancel()
        await task.value
        #expect(requests == ["Hello everyone", "Hello everyone welcome to the meeting", "Hello everyone welcome to the meeting today"])
        if starts.count >= 2 {
            #expect(starts[0].duration(to: starts[1]) >= .milliseconds(600))
        }
        #expect(stream.captions.first?.translatedSourceText == cap.text)
        #expect(translator.pending(for: .en).isEmpty)
    }

    @Test("cancelled translation remains eligible for a replacement session")
    func cancelledTranslationCanRetry() async {
        let settings = SettingsStore()
        let oldEnabled = settings.translationEnabled
        let oldTarget = settings.translationTargetLanguage
        defer {
            settings.translationEnabled = oldEnabled
            settings.translationTargetLanguage = oldTarget
        }
        settings.translationEnabled = true
        settings.translationTargetLanguage = .zh
        let stream = CaptionStream()
        let translator = CaptionTranslator(stream: stream, settings: settings)
        let cap = Caption(source: .system, text: "Hello everyone", language: .en)
        stream.applyCaption(cap)
        let task = Task { @MainActor in
            await translator.run(source: .en) { _ in throw CancellationError() }
        }
        await expectTranslationTaskToFinish(task)
        #expect(stream.captions.first?.translation == nil)
        #expect(translator.pending(for: .en).map(\.id) == [cap.id])
    }

    @Test("target changes and cancellation discard late responses", arguments: ["target", "cancel", "disabled"])
    func lateTranslationIsDiscarded(change: String) async {
        let settings = SettingsStore()
        let oldEnabled = settings.translationEnabled
        let oldTarget = settings.translationTargetLanguage
        defer {
            settings.translationEnabled = oldEnabled
            settings.translationTargetLanguage = oldTarget
        }
        settings.translationEnabled = true
        settings.translationTargetLanguage = .zh
        let stream = CaptionStream()
        let translator = CaptionTranslator(stream: stream, settings: settings)
        stream.applyCaption(Caption(source: .system, text: "Hello everyone", language: .en))
        let task = Task { @MainActor in
            await translator.run(source: .en) { _ in
                switch change {
                case "target": settings.translationTargetLanguage = .ja
                case "disabled": settings.translationEnabled = false
                default: withUnsafeCurrentTask { $0?.cancel() }
                }
                return "大家好"
            }
        }
        await expectTranslationTaskToFinish(task)
        #expect(stream.captions.first?.translation == nil)
    }

    private func expectTranslationTaskToFinish(_ task: Task<Void, Never>) async {
        let watchdog = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(5))
                Issue.record("Translation task did not exit")
                task.cancel()
            } catch {}
        }
        await task.value
        watchdog.cancel()
        await watchdog.value
    }

    @Test("failed interim requests do not block the final text", arguments: [false, true])
    func failedInterimStillTranslatesFinal(emptyResponse: Bool) async throws {
        let settings = SettingsStore()
        let oldEnabled = settings.translationEnabled
        let oldTarget = settings.translationTargetLanguage
        defer {
            settings.translationEnabled = oldEnabled
            settings.translationTargetLanguage = oldTarget
        }
        settings.translationEnabled = true
        settings.translationTargetLanguage = .zh
        let stream = CaptionStream()
        let translator = CaptionTranslator(stream: stream, settings: settings)
        var cap = Caption(source: .system, text: "Hello everyone", language: .en)
        stream.applyCaption(cap)
        var attempts = 0
        let task = Task { @MainActor in
            await translator.run(source: .en) { text in
                attempts += 1
                if attempts == 1 {
                    cap.text += " welcome"
                    cap.isFinal = true
                    stream.applyCaption(cap)
                    if emptyResponse { return "" }
                    throw URLError(.timedOut)
                }
                #expect(text == cap.text)
                return "大家好，欢迎"
            }
        }
        defer { task.cancel() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while stream.captions.first?.translation == nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        task.cancel()
        await task.value
        #expect(attempts == 2)
        #expect(stream.captions.first?.translatedSourceText == cap.text)
    }

    @Test("slow live requests cannot starve final translations", .timeLimit(.minutes(1)))
    func slowLiveTranslationAllowsFinals() async throws {
        let settings = SettingsStore()
        let oldEnabled = settings.translationEnabled
        let oldTarget = settings.translationTargetLanguage
        defer {
            settings.translationEnabled = oldEnabled
            settings.translationTargetLanguage = oldTarget
        }
        settings.translationEnabled = true
        settings.translationTargetLanguage = .zh
        let stream = CaptionStream()
        let translator = CaptionTranslator(stream: stream, settings: settings)
        let final = Caption(source: .system, text: "Earlier speech", language: .en, isFinal: true)
        var live = Caption(source: .system, text: "Current speech", language: .en)
        stream.applyCaption(final)
        stream.applyCaption(live)
        var requests: [String] = []
        let task = Task { @MainActor in
            await translator.run(source: .en) { text in
                requests.append(text)
                if text == final.text { return "先前的发言" }
                live.text += " continuing"
                stream.applyCaption(live)
                try await Task.sleep(for: .milliseconds(650))
                return "正在发言"
            }
        }
        defer { task.cancel() }
        let clock = ContinuousClock()
        // Generous deadline: under full-suite parallel load the 650 ms
        // sleeps inside the handler plus translator scheduling can easily
        // exceed a tight budget. 10 s keeps the test deterministic.
        let deadline = clock.now.advanced(by: .seconds(10))
        while stream.captions.first?.translation == nil, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        task.cancel()
        await task.value
        #expect(requests.prefix(3) == ["Current speech", "Current speech continuing", "Earlier speech"])
        #expect(stream.captions.first?.translatedSourceText == final.text)
    }

    @Test("deleteCaption on an unknown id is a silent no-op")
    func deleteUnknownIDNoop() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let stream = CaptionStream()
        stream.attach(settings: SettingsStore(), history: temp.store)
        stream.applyCaption(CaptionFixtures.caption(text: "x"))
        #expect(stream.captions.count == 1)
        stream.deleteCaption(UUID())
        #expect(stream.captions.count == 1)
    }

    // MARK: - Session switching

    @Test("newSession flushes the prior session and creates a fresh one")
    func newSessionFlushesAndSwitches() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let settings = SettingsStore()
        let stream = CaptionStream()
        stream.attach(settings: settings, history: temp.store)

        let priorID = stream.activeSession.id
        stream.applyCaption(CaptionFixtures.caption(text: "first"))
        stream.newSession()

        // The previously-active session should be persisted with 1 caption.
        let priorOnDisk = try #require(temp.store.load(id: priorID))
        #expect(priorOnDisk.captions.count == 1)

        // The new active session is empty and has a distinct id.
        #expect(stream.captions.isEmpty)
        #expect(stream.activeSession.id != priorID)
        #expect(settings.activeChatID == stream.activeSession.id)
    }

    @Test("activate switches to a known existing session and loads its captions")
    func activateSwitchesSession() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let settings = SettingsStore()
        let stream = CaptionStream()

        // Seed a second session on disk before attach.
        let seededID = "2026-02-02-02-02-02"
        var seeded = ChatSession(id: seededID, createdAt: Date(timeIntervalSince1970: 1_700_001_000))
        seeded.captions = [
            CaptionFixtures.caption(source: .system, text: "one"),
            CaptionFixtures.caption(source: .microphone, text: "two"),
        ]
        temp.store.save(seeded)

        stream.attach(settings: settings, history: temp.store)
        stream.activate(sessionID: seededID)

        #expect(stream.activeSession.id == seededID)
        #expect(stream.captions.count == 2)
        #expect(settings.activeChatID == seededID)
    }

    @Test("activate on an unknown id is a silent no-op")
    func activateUnknownNoop() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let stream = CaptionStream()
        stream.attach(settings: SettingsStore(), history: temp.store)
        let priorID = stream.activeSession.id

        stream.activate(sessionID: "session-that-does-not-exist")

        #expect(stream.activeSession.id == priorID)
    }

    @Test("activate on the currently-active id is a silent no-op")
    func activateCurrentNoop() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let stream = CaptionStream()
        stream.attach(settings: SettingsStore(), history: temp.store)
        let priorID = stream.activeSession.id
        stream.applyCaption(CaptionFixtures.caption(text: "x"))

        stream.activate(sessionID: priorID)

        // Captions should be untouched (no reload-from-disk clobber).
        #expect(stream.captions.count == 1)
    }

    // MARK: - Autosave debounce

    @Test("flushNow is idempotent — repeated calls don't corrupt the file", .timeLimit(.minutes(1)))
    func flushNowIdempotent() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let stream = CaptionStream()
        stream.attach(settings: SettingsStore(), history: temp.store)
        stream.applyCaption(CaptionFixtures.caption(text: "x"))
        for _ in 0..<20 { stream.flushNow() }
        let loaded = try #require(temp.store.load(id: stream.activeSession.id))
        #expect(loaded.captions.count == 1)
    }

    @Test(
        "debounced autosave eventually persists after a burst of mutations",
        .timeLimit(.minutes(1))
    )
    func debouncedAutosaveEventuallyPersists() async throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let stream = CaptionStream()
        stream.attach(settings: SettingsStore(), history: temp.store)
        let sessionID = stream.activeSession.id

        // Make rapid mutations without calling flushNow — the debounce
        // (1.5s) should persist the captions into the bootstrapped session.
        for i in 0..<5 {
            stream.applyCaption(CaptionFixtures.caption(text: "burst-\(i)"))
        }

        let memCount = stream.captions.count
        #expect(memCount == 5)

        // Poll the file every 200 ms up to 30 s. Avoids hardcoding a single
        // long sleep, which gets flaky under parallel test load where
        // Task.sleep budgets stretch.
        let deadline = Date().addingTimeInterval(30.0)
        var observed = 0
        while Date() < deadline {
            if let loaded = temp.store.load(id: sessionID) {
                observed = loaded.captions.count
                if observed == memCount { break }
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        #expect(observed == memCount, "expected on-disk caption count to converge to \(memCount), got \(observed)")
    }

    // MARK: - State machine (idle paths only)

    @Test("dismissError clears an error state but leaves other states untouched")
    func dismissErrorOnlyClearsErrorState() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let stream = CaptionStream()
        stream.attach(settings: SettingsStore(), history: temp.store)

        // Fresh stream is .idle. dismissError() is a no-op.
        #expect(stream.state == .idle)
        stream.dismissError()
        #expect(stream.state == .idle)
    }

    @Test("source configuration failure and dismissal preserve existing captions")
    func sourceFailurePreservesCaptions() async throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let settings = SettingsStore()
        let oldMic = settings.captureMicrophone
        let oldSystem = settings.captureSystemAudio
        let oldEngine = settings.transcriptionEngine
        let oldChat = settings.activeChatID
        defer {
            settings.captureMicrophone = oldMic
            settings.captureSystemAudio = oldSystem
            settings.transcriptionEngine = oldEngine
            settings.activeChatID = oldChat
        }
        settings.transcriptionEngine = .deepgram
        settings.captureMicrophone = false
        settings.captureSystemAudio = false
        settings.activeChatID = nil
        let stream = CaptionStream()
        stream.attach(settings: settings, history: temp.store)
        stream.applyCaption(CaptionFixtures.caption(text: "Existing context"))
        let ids = stream.captions.map(\.id)

        await stream.start()

        guard case .error = stream.state else {
            Issue.record("Both sources disabled must fail before requesting permissions")
            return
        }
        #expect(stream.errorRecovery == .audioSettings)
        #expect(stream.captions.map(\.id) == ids)
        #expect(!stream.activeMicrophone)
        #expect(!stream.activeSystemAudio)
        #expect(!stream.hasPendingSourceChanges)
        #expect(!stream.isCleaningUp)
        stream.dismissError()
        #expect(stream.state == .idle)
        #expect(stream.captions.map(\.id) == ids)
        stream.flushNow()
    }

    @Test("applying source changes while idle does not start capture")
    func applySourcesWhileIdleIsNoOp() async {
        let stream = CaptionStream()
        await stream.applySourceChanges()
        #expect(stream.state == .idle)
        #expect(!stream.activeMicrophone)
        #expect(!stream.activeSystemAudio)
        #expect(!stream.hasPendingSourceChanges)
        #expect(stream.micLevel == 0)
        #expect(stream.systemLevel == 0)
    }

    @Test("State.isRunning / isBusy classification")
    func stateClassification() {
        #expect(CaptionStream.State.idle.isRunning == false)
        #expect(CaptionStream.State.idle.isBusy == false)

        #expect(CaptionStream.State.running.isRunning == true)
        #expect(CaptionStream.State.running.isBusy == false)

        #expect(CaptionStream.State.checkingPermissions.isRunning == false)
        #expect(CaptionStream.State.checkingPermissions.isBusy == true)

        #expect(CaptionStream.State.starting.isRunning == false)
        #expect(CaptionStream.State.starting.isBusy == true)

        #expect(CaptionStream.State.stopping.isRunning == false)
        #expect(CaptionStream.State.stopping.isBusy == true)

        #expect(CaptionStream.State.loadingModel(progress: 0.5, message: "x").isBusy == true)
        #expect(CaptionStream.State.error("boom").isRunning == false)
        #expect(CaptionStream.State.error("boom").isBusy == false)
    }

    // MARK: - Speaker canonicalisation

    @Test("mic speaker 0 and system speaker 0 become distinct global speakers")
    func crossSourceSpeakersGetDistinctGlobals() {
        let stream = CaptionStream()
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        stream.applyCaption(Caption(id: UUID(), source: .microphone, text: "hello from me",
                                    isFinal: true, startedAt: base, updatedAt: base, speaker: 0))
        stream.applyCaption(Caption(id: UUID(), source: .system, text: "hello from them",
                                    isFinal: true, startedAt: base.addingTimeInterval(1),
                                    updatedAt: base, speaker: 0))

        let micSpeaker = stream.captions.first { $0.source == .microphone }?.speaker
        let sysSpeaker = stream.captions.first { $0.source == .system }?.speaker
        #expect(micSpeaker != nil)
        #expect(sysSpeaker != nil)
        #expect(micSpeaker != sysSpeaker, "Different sources with the same engine index must not share a label")

        // Same (source, engine index) pair keeps its global id on updates.
        stream.applyCaption(Caption(id: UUID(), source: .system, text: "them again",
                                    isFinal: true, startedAt: base.addingTimeInterval(2),
                                    updatedAt: base, speaker: 0))
        #expect(stream.captions.last?.speaker == sysSpeaker)

        // A second voice on the mic gets the next free global id.
        stream.applyCaption(Caption(id: UUID(), source: .microphone, text: "another local voice",
                                    isFinal: true, startedAt: base.addingTimeInterval(3),
                                    updatedAt: base, speaker: 1))
        let secondMic = stream.captions.last?.speaker
        #expect(secondMic != micSpeaker)
        #expect(secondMic != sysSpeaker)
    }

    @Test("legacy session with colliding per-source speakers is renumbered on load")
    func legacySpeakersRenumberedOnAttach() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }

        // Simulate a session persisted by a build before the global map:
        // both sources stored their raw engine speaker 0 — two different
        // people that would both badge as "Speaker 1".
        let priorID = "2026-01-02-09-00-00"
        var prior = ChatSession(id: priorID, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        prior.captions = [
            Caption(id: UUID(), source: .microphone, text: "me first", isFinal: true,
                    startedAt: base, updatedAt: base, speaker: 0),
            Caption(id: UUID(), source: .system, text: "them second", isFinal: true,
                    startedAt: base.addingTimeInterval(5), updatedAt: base, speaker: 0),
        ]
        temp.store.save(prior)

        let settings = SettingsStore()
        settings.activeChatID = priorID
        let stream = CaptionStream()
        stream.attach(settings: settings, history: temp.store)

        let micSpeaker = stream.captions.first { $0.source == .microphone }?.speaker
        let sysSpeaker = stream.captions.first { $0.source == .system }?.speaker
        #expect(micSpeaker == 0)
        #expect(sysSpeaker == 1, "The system-side voice must get a distinct global id after the legacy renumber")
        #expect(micSpeaker != sysSpeaker)

        // New captions continue the renumbered mapping: the same system
        // voice keeps its new global id.
        stream.applyCaption(Caption(id: UUID(), source: .system, text: "them again", isFinal: true,
                                    startedAt: base.addingTimeInterval(10), updatedAt: base, speaker: 0))
        #expect(stream.captions.last?.speaker == 1)

        // The mapping round-trips through a save + reload.
        stream.flushNow()
        let reloaded = try #require(temp.store.load(id: priorID))
        #expect(reloaded.speakerMap?.isEmpty == false)
        #expect(reloaded.speakerMap?["microphone:0"] == 0)
        #expect(reloaded.speakerMap?["system:0"] == 1)
        #expect(reloaded.captions.last { $0.source == .system }?.speaker == 1)
    }

    @Test("streamResumed resets that source's speaker namespace, inserts a notice, and leaves the other source untouched")
    func streamResumedResetsSpeakerNamespace() {
        let stream = CaptionStream()
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // Pre-reconnect: mic speaker 0 → global 0, system speaker 0 → global 1.
        stream.applyCaption(Caption(id: UUID(), source: .microphone, text: "me",
                                    isFinal: true, startedAt: base, updatedAt: base, speaker: 0))
        stream.applyCaption(Caption(id: UUID(), source: .system, text: "them",
                                    isFinal: true, startedAt: base.addingTimeInterval(1),
                                    updatedAt: base, speaker: 0))
        let micBefore = stream.captions.first { $0.source == .microphone }?.speaker
        let sysBefore = stream.captions.first { $0.source == .system }?.speaker
        #expect(micBefore == 0)
        #expect(sysBefore == 1)

        // System stream drops and reconnects.
        stream.handleEngineEvent(.streamResumed, source: .system)

        // A notice marker landed in the timeline.
        #expect(stream.captions.contains { $0.notice == .streamResumed })
        #expect(stream.captions.first { $0.notice == .streamResumed }?.text.isEmpty == true)

        // The same engine raw index on system now maps to a NEW global
        // id — post-reconnect labels are a fresh namespace.
        stream.applyCaption(Caption(id: UUID(), source: .system, text: "them after reconnect",
                                    isFinal: true, startedAt: base.addingTimeInterval(2),
                                    updatedAt: base, speaker: 0))
        let sysAfter = stream.captions.last?.speaker
        #expect(sysAfter != sysBefore)
        #expect(sysAfter != micBefore)

        // Mic labels are unaffected by the system-side reset.
        stream.applyCaption(Caption(id: UUID(), source: .microphone, text: "me still",
                                    isFinal: true, startedAt: base.addingTimeInterval(3),
                                    updatedAt: base, speaker: 0))
        #expect(stream.captions.last?.speaker == micBefore)
    }

    @Test("streamResumed on a source without labels yet is a silent no-op")
    func streamResumedWithoutLabelsIsNoop() {
        let stream = CaptionStream()

        // No speaker labels exist at all — nothing to disclaim.
        stream.handleEngineEvent(.streamResumed, source: .system)

        #expect(stream.captions.isEmpty)
    }

    // MARK: - Bubble silence decision

    @Test("bubbleShouldClose: no speech activity → closes after the threshold")
    func bubbleShouldCloseWithoutSpeechActivity() {
        let now = Date()
        #expect(CaptionStream.bubbleShouldClose(
            lastUpdatedAt: now.addingTimeInterval(-2.5),
            lastSpeechActivity: nil,
            sentenceComplete: false,
            threshold: 2.0,
            now: now))
        #expect(!CaptionStream.bubbleShouldClose(
            lastUpdatedAt: now.addingTimeInterval(-1.5),
            lastSpeechActivity: nil,
            sentenceComplete: false,
            threshold: 2.0,
            now: now))
    }

    @Test("bubbleShouldClose: recent speech activity holds the bubble open past the caption timeout")
    func bubbleShouldCloseHoldsForSpeechActivity() {
        // The scenario the speech-activity event exists for: the engine
        // is a slow local Whisper whose decode takes longer than the
        // silence threshold, so caption updates go stale WHILE the
        // speaker keeps talking. Closing on `lastUpdatedAt` alone split
        // every sentence at ~threshold intervals.
        let now = Date()
        #expect(!CaptionStream.bubbleShouldClose(
            lastUpdatedAt: now.addingTimeInterval(-5),
            lastSpeechActivity: now.addingTimeInterval(-0.5),
            sentenceComplete: false,
            threshold: 2.0,
            now: now),
                "speaker still talking — must hold the bubble open")

        // Speech stopped 3 s ago and captions went stale 5 s ago → the
        // speaker is genuinely idle → close.
        #expect(CaptionStream.bubbleShouldClose(
            lastUpdatedAt: now.addingTimeInterval(-5),
            lastSpeechActivity: now.addingTimeInterval(-3),
            sentenceComplete: false,
            threshold: 2.0,
            now: now))

        // Speech activity OLDER than the last caption update must not
        // extend anything — `max(lastUpdatedAt, lastSpeechActivity)` is
        // what counts.
        #expect(CaptionStream.bubbleShouldClose(
            lastUpdatedAt: now.addingTimeInterval(-3),
            lastSpeechActivity: now.addingTimeInterval(-8),
            sentenceComplete: false,
            threshold: 2.0,
            now: now))
    }

    @Test("bubbleShouldClose: sentence-complete short window applies only once speech is idle")
    func bubbleShouldCloseSentenceCompleteShortWindow() {
        let now = Date()
        // Complete sentence + engine final → the shorter 0.8 s window
        // closes the bubble well before the full threshold.
        #expect(CaptionStream.bubbleShouldClose(
            lastUpdatedAt: now.addingTimeInterval(-0.9),
            lastSpeechActivity: nil,
            sentenceComplete: true,
            threshold: 2.0,
            now: now))
        // Incomplete sentence at the same age → keep waiting.
        #expect(!CaptionStream.bubbleShouldClose(
            lastUpdatedAt: now.addingTimeInterval(-0.9),
            lastSpeechActivity: nil,
            sentenceComplete: false,
            threshold: 2.0,
            now: now))
        // Sentence complete but the speaker already resumed — hold the
        // bubble; the next utterance appends instead of forking.
        #expect(!CaptionStream.bubbleShouldClose(
            lastUpdatedAt: now.addingTimeInterval(-0.9),
            lastSpeechActivity: now.addingTimeInterval(-0.2),
            sentenceComplete: true,
            threshold: 2.0,
            now: now))
    }

    // MARK: - Speaker renaming

    @Test("renameSpeaker changes the display name and persists with the session")
    func renameSpeakerPersists() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let stream = CaptionStream()
        stream.attach(settings: SettingsStore(), history: temp.store)

        // Two speakers show up.
        stream.applyCaption(Caption(id: UUID(), source: .microphone, text: "me", isFinal: true, speaker: 0))
        stream.applyCaption(Caption(id: UUID(), source: .system, text: "them", isFinal: true, speaker: 0))
        #expect(stream.knownSpeakerIDs == [0, 1])
        #expect(stream.speakerDisplayName(0) == "Speaker 1")
        #expect(stream.speakerDisplayName(1) == "Speaker 2")

        // Rename both.
        stream.renameSpeaker(0, to: "张三")
        stream.renameSpeaker(1, to: "  Alice  ")
        #expect(stream.speakerDisplayName(0) == "张三")
        // Whitespace is trimmed.
        #expect(stream.speakerDisplayName(1) == "Alice")

        // Names round-trip through the session save + reload.
        stream.flushNow()
        let reloaded = try #require(temp.store.load(id: stream.activeSession.id))
        #expect(reloaded.speakerNames?["0"] == "张三")
        #expect(reloaded.speakerNames?["1"] == "Alice")

        // Clearing a name falls back to the default label.
        stream.renameSpeaker(0, to: "   ")
        #expect(stream.speakerDisplayName(0) == "Speaker 1")
        stream.flushNow()
        let cleared = try #require(temp.store.load(id: stream.activeSession.id))
        #expect(cleared.speakerNames?["0"] == nil)
    }
}
