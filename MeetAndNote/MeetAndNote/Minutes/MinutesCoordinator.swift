import AppKit
import Foundation
import Observation
import OSLog

nonisolated struct MinutesConfirmation: Identifiable, Sendable {
    let id: UUID
    let snapshot: TranscriptSnapshot
    let selection: MinutesSelection
}

@MainActor
@Observable
final class MinutesCoordinator {
    var configuration = MinutesConfiguration() {
        didSet {
            guard !isRestoring else { return }
            invalidateConfirmation()
            if result != nil { isStale = true }
            scheduleDraftSave()
        }
    }
    var selection = MinutesSelection() {
        didSet {
            guard !isRestoring else { return }
            invalidateConfirmation()
            if selection.provider != oldValue.provider {
                let model = providerPreferences[selection.provider.rawValue]
                isRestoring = true
                selection = MinutesSelection(provider: selection.provider, modelID: model)
                isRestoring = false
            }
            providerPreferences["selectedProvider"] = selection.provider.rawValue
            providerPreferences[selection.provider.rawValue] = selection.modelID
            do { try store.saveProviderPreferences(providerPreferences) }
            catch { report(error) }
        }
    }
    var isPresented = false
    private(set) var result: MeetingMinutes?
    private(set) var errorMessage: String?
    private(set) var statusMessage: String?
    private(set) var isGenerating = false
    private(set) var isPreparing = false
    private(set) var progress = ""
    private(set) var hasUnsavedResult = false
    private(set) var isStale = false
    private(set) var confirmation: MinutesConfirmation?

    @ObservationIgnored private let stream: CaptionStream
    @ObservationIgnored private let history: ChatHistoryStore
    @ObservationIgnored private let store: MinutesStore
    @ObservationIgnored private let generator: any MinutesGenerating
    @ObservationIgnored private let credentials: @Sendable (MinutesProvider) -> Bool
    @ObservationIgnored private var isRestoring = false
    @ObservationIgnored private var sessionID: String?
    @ObservationIgnored private var sessionCreatedAt: Date?
    @ObservationIgnored private var sessionToken: MinutesSessionToken?
    @ObservationIgnored private var taskID: UUID?
    @ObservationIgnored private var generationTask: Task<Void, Never>?
    @ObservationIgnored private var preparationTask: Task<TranscriptSnapshot, Error>?
    @ObservationIgnored private var draftTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var draftRevision = 0
    @ObservationIgnored private var providerPreferences: [String: String] = [:]
    @ObservationIgnored private var confirmedCaptions: [Caption] = []
    @ObservationIgnored private var pendingDrafts: [String: PendingDraft] = [:]
    @ObservationIgnored private var pendingResults: [String: PendingResult] = [:]
    @ObservationIgnored private var inputReadable = false
    @ObservationIgnored private var resultReadable = false
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?

    private struct PendingDraft {
        let configuration: MinutesConfiguration
        let createdAt: Date
        let token: MinutesSessionToken
    }

    private struct PendingResult {
        let minutes: MeetingMinutes
        let token: MinutesSessionToken
    }

    init(
        stream: CaptionStream,
        history: ChatHistoryStore,
        generator: any MinutesGenerating = MinutesGenerator(),
        store: MinutesStore? = nil,
        credentials: @escaping @Sendable (MinutesProvider) -> Bool = {
            !MinutesCredentials.resolve($0).isEmpty
        }
    ) {
        self.stream = stream
        self.history = history
        self.store = store ?? MinutesStore(history: history)
        self.generator = generator
        self.credentials = credentials
        observeLifecycle()
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    deinit {
        generationTask?.cancel()
        preparationTask?.cancel()
        draftTask?.cancel()
        refreshTask?.cancel()
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
    }

    var sessionTitle: String {
        if sessionID == stream.activeSession.id { return stream.activeSession.displayName }
        return configuration.context.title
    }

    private var credentialRevision = 0

    func refreshCredentials() {
        credentialRevision += 1
        invalidateConfirmation()
    }

    var credentialAvailable: Bool {
        _ = credentialRevision
        return credentials(selection.provider)
    }
    var hasPendingSave: Bool { hasUnsavedResult || !pendingDrafts.isEmpty }

    var providerDiffers: Bool {
        guard let result else { return false }
        return result.providerID != selection.provider.rawValue || result.requestedModel != selection.modelID
    }

    private var streamIsStable: Bool {
        guard !stream.isCleaningUp else { return false }
        switch stream.state {
        case .idle, .error: return true
        default: return false
        }
    }

    var generationUnavailableReason: String? {
        if !streamIsStable { return "请先停止转写并等待收尾；现在仍可填写会议资料。" }
        if isGenerating || isPreparing { return "正在处理本次生成。" }
        if hasUnsavedResult { return "请先保存现有结果，或复制后明确删除，再重新生成。" }
        if !inputReadable || !resultReadable { return "会议资料或纪要读取失败，请先处理文件错误后重新打开。" }
        if sessionID != stream.activeSession.id { return "会议已经切换，请重新打开纪要。" }
        if !credentialAvailable { return "请在设置 → 会议纪要中配置 \(selection.provider.displayName) API Key。" }
        if selection.model == nil { return "请选择受支持的模型。" }
        if !stream.captions.contains(where: { $0.imageFilename == nil && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return "当前会议尚无有效转写文字。"
        }
        do { try configuration.validate() }
        catch { return safeMessage(error) }
        return nil
    }

    var canGenerate: Bool { generationUnavailableReason == nil }

    func open() {
        if isPresented, sessionID == stream.activeSession.id { return }
        close()
        isPresented = true
        errorMessage = nil
        statusMessage = nil
        result = nil
        hasUnsavedResult = false
        isStale = false
        inputReadable = false
        resultReadable = false
        sessionID = stream.activeSession.id
        sessionCreatedAt = stream.activeSession.createdAt
        let id = stream.activeSession.id
        isRestoring = true
        defer { isRestoring = false }
        do {
            sessionToken = try history.minutesSessionToken(id: id)
            providerPreferences = try store.loadProviderPreferences()
            let provider = providerPreferences["selectedProvider"].flatMap(MinutesProvider.init(rawValue:)) ?? .deepseek
            selection = MinutesSelection(provider: provider, modelID: providerPreferences[provider.rawValue])
            let defaults = try store.loadDefaults() ?? MinutesDefaults()
            if let pending = pendingDrafts[id], pending.token == sessionToken {
                configuration = pending.configuration
                statusMessage = "有尚未保存的会议资料，可重试保存。"
            } else {
                configuration = try store.loadInput(sessionID: id)
                    ?? .initial(title: stream.activeSession.title ?? "", createdAt: stream.activeSession.createdAt, defaults: defaults)
            }
            inputReadable = true
            if let pending = pendingResults[id], pending.token == sessionToken {
                result = pending.minutes
                hasUnsavedResult = true
                statusMessage = "纪要尚未保存，请重试保存或先复制备份。"
            } else {
                result = try store.loadMinutes(sessionID: id)
            }
            if let result, result.sessionID != id || !sameDate(result.sessionCreatedAt, stream.activeSession.createdAt) {
                throw MinutesError.invalidResponse
            }
            resultReadable = true
            scheduleStalenessRefresh()
        } catch { report(error) }
    }

    func close() {
        flushDraft()
        cancel()
        refreshTask?.cancel()
        refreshTask = nil
        isPresented = false
    }

    func clearError() { errorMessage = nil }

    func saveDefaults() {
        do {
            try configuration.validate()
            try store.saveDefaults(MinutesDefaults(
                formatTemplate: configuration.effectiveTemplate,
                additionalPrompt: configuration.additionalPrompt
            ))
            statusMessage = "已设为以后会议的默认格式与要求；不会复制客户或参会人。"
        } catch { report(error) }
    }

    func restoreDefaults() {
        configuration.formatTemplate = MinutesConfiguration.defaultTemplate
        configuration.additionalPrompt = ""
        statusMessage = "已恢复当前会议的内置格式；其他会议不受影响。"
    }

    func prepareConfirmation() async {
        guard canGenerate, let id = sessionID, let createdAt = sessionCreatedAt else { return }
        flushDraft()
        guard pendingDrafts[id] == nil else { return }
        errorMessage = nil
        isPreparing = true
        let requestID = UUID()
        taskID = requestID
        let captions = stream.captions
        let input = configuration
        let selected = selection
        let speakerNames = stream.activeSession.speakerNames
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try TranscriptSnapshot(sessionID: id, sessionCreatedAt: createdAt, captions: captions, configuration: input,
                                          speakerNames: speakerNames)
        }
        preparationTask = worker
        do {
            let snapshot = try await worker.value
            guard taskID == requestID, isPresented, streamIsStable,
                  stream.activeSession.id == id, configuration == input,
                  selection == selected, stream.captions == captions else {
                if taskID == requestID { cancel() }
                return
            }
            try selected.validate()
            confirmation = MinutesConfirmation(id: requestID, snapshot: snapshot, selection: selected)
            confirmedCaptions = captions
            isPreparing = false
            preparationTask = nil
        } catch {
            guard taskID == requestID else { return }
            isPreparing = false
            preparationTask = nil
            taskID = nil
            report(error)
        }
    }

    func dismissConfirmation() {
        confirmation = nil
        confirmedCaptions = []
        if !isGenerating { taskID = nil }
    }

    func generateConfirmed() {
        guard let confirmed = confirmation, canGenerate,
              confirmed.selection == selection, confirmed.snapshot.configuration == configuration,
              stream.captions == confirmedCaptions, stream.activeSession.id == confirmed.snapshot.sessionID,
              let token = sessionToken else {
            dismissConfirmation()
            errorMessage = "输入或生成配置已变化，请重新检查并确认。"
            return
        }
        let captions = confirmedCaptions
        confirmation = nil
        confirmedCaptions = []
        let requestID = confirmed.id
        taskID = requestID
        isGenerating = true
        refreshTask?.cancel()
        refreshTask = nil
        progress = "整理会议文本…"
        statusMessage = nil
        errorMessage = nil
        let generator = self.generator
        Log.diagnostics.record(.minutesStarted, taskID: requestID, selection: confirmed.selection,
            metrics: [.inputBytes: confirmed.snapshot.sources.reduce(0) { $0 + $1.text.utf8.count }])
        generationTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard let owner = self, owner.taskID == requestID, owner.isPresented,
                      owner.streamIsStable, owner.stream.activeSession.id == confirmed.snapshot.sessionID,
                      owner.stream.captions == captions,
                      try owner.history.minutesSessionToken(id: confirmed.snapshot.sessionID) == token else {
                    throw MinutesError.cancelled
                }
                let minutes = try await DiagnosticContext.$taskID.withValue(requestID) {
                    try await generator.generate(snapshot: confirmed.snapshot, selection: confirmed.selection) { [weak self] phase in
                        Task { @MainActor [weak self] in
                            guard let self, self.taskID == requestID else { return }
                            self.progress = phase
                        }
                    }
                }
                try Task.checkCancellation()
                guard let self, self.taskID == requestID else { return }
                guard self.isPresented, self.streamIsStable,
                      self.stream.activeSession.id == confirmed.snapshot.sessionID,
                      self.stream.captions == captions,
                      self.configuration == confirmed.snapshot.configuration,
                      self.selection == confirmed.selection,
                      try self.history.minutesSessionToken(id: confirmed.snapshot.sessionID) == token else {
                    self.cancel()
                    self.errorMessage = "会议或输入已变化，未保存本次结果。请重新生成。"
                    return
                }
                try minutes.validate()
                guard minutes.inputFingerprint == confirmed.snapshot.fingerprint,
                      minutes.sessionID == confirmed.snapshot.sessionID,
                      self.sameDate(minutes.sessionCreatedAt, confirmed.snapshot.sessionCreatedAt) else {
                    throw MinutesError.invalidResponse
                }
                self.result = minutes
                self.hasUnsavedResult = true
                self.pendingResults[minutes.sessionID] = PendingResult(minutes: minutes, token: token)
                self.isStale = false
                do {
                    try self.store.saveMinutes(minutes, token: token)
                    self.pendingResults.removeValue(forKey: minutes.sessionID)
                    self.hasUnsavedResult = false
                    self.statusMessage = "纪要已保存在本机，请核对关键结论与原文。"
                    Log.diagnostics.record(.minutesSaved, taskID: requestID)
                } catch {
                    Log.diagnostics.record(.minutesSaveFailed, level: .error, taskID: requestID, error: error)
                    self.report(error)
                }
                self.finishGeneration()
            } catch {
                guard let self, self.taskID == requestID else { return }
                self.finishGeneration()
                if !(error is CancellationError) { self.report(error) }
            }
        }
    }

    func cancel() {
        if isGenerating, let id = taskID { Log.diagnostics.record(.minutesCancelled, taskID: id) }
        taskID = nil
        generationTask?.cancel()
        generationTask = nil
        preparationTask?.cancel()
        preparationTask = nil
        isGenerating = false
        isPreparing = false
        progress = ""
        confirmation = nil
        confirmedCaptions = []
    }

    func retrySave() {
        errorMessage = nil
        flushDraft()
        guard hasUnsavedResult, let result, let token = sessionToken else { return }
        do {
            try store.saveMinutes(result, token: token)
            pendingResults.removeValue(forKey: result.sessionID)
            hasUnsavedResult = false
            statusMessage = "已保存到本机。"
        } catch { report(error) }
    }

    func deleteResult() {
        cancel()
        refreshTask?.cancel()
        refreshTask = nil
        guard let id = sessionID else { return }
        do {
            try store.deleteMinutes(sessionID: id)
            pendingResults.removeValue(forKey: id)
            result = nil
            hasUnsavedResult = false
            isStale = false
            resultReadable = true
            statusMessage = "已删除纪要，会议资料和转写仍保留。"
        } catch { report(error) }
    }

    func prepareForDeletion(ids: Set<String>) {
        for id in ids {
            pendingDrafts.removeValue(forKey: id)
            pendingResults.removeValue(forKey: id)
        }
        guard let id = sessionID, ids.contains(id) else { return }
        draftTask?.cancel()
        draftTask = nil
        draftRevision += 1
        refreshTask?.cancel()
        cancel()
        inputReadable = false
        sessionID = nil
        sessionCreatedAt = nil
        sessionToken = nil
        result = nil
        hasUnsavedResult = false
        isPresented = false
    }

    func markdown() throws -> String {
        guard let result else { throw MinutesError.invalidInput("尚无可导出的纪要。") }
        return try MinutesMarkdown.render(result, isStale: resultIsStale(result))
    }

    func readableText() throws -> String {
        guard let result else { throw MinutesError.invalidInput("尚无可复制的纪要。") }
        try result.validate()
        return MinutesReadingDocument(minutes: result, isStale: resultIsStale(result)).text.string
    }

    private func resultIsStale(_ result: MeetingMinutes) -> Bool {
        guard let id = sessionID, id == stream.activeSession.id else { return true }
        let current = try? TranscriptSnapshot(sessionID: id, sessionCreatedAt: stream.activeSession.createdAt,
                                              captions: stream.captions, configuration: configuration,
                                              speakerNames: stream.activeSession.speakerNames)
        return current?.fingerprint != result.inputFingerprint
    }

    func exportMarkdown(for session: ChatSession) throws -> String? {
        if pendingResults[session.id] != nil || pendingDrafts[session.id] != nil {
            throw MinutesError.storageFailure
        }
        guard let minutes = try store.loadMinutes(sessionID: session.id) else { return nil }
        guard sameDate(minutes.sessionCreatedAt, session.createdAt) else { throw MinutesError.invalidResponse }
        let input: MinutesConfiguration
        if session.id == sessionID, isPresented {
            input = configuration
        } else {
            input = try store.loadInput(sessionID: session.id) ?? minutes.configuration
        }
        let snapshot = try? TranscriptSnapshot(sessionID: session.id, sessionCreatedAt: session.createdAt,
                                               captions: session.captions, configuration: input,
                                               speakerNames: session.speakerNames)
        return try MinutesMarkdown.render(minutes, isStale: snapshot?.fingerprint != minutes.inputFingerprint)
    }

    private func scheduleDraftSave() {
        guard inputReadable, let id = sessionID, let createdAt = sessionCreatedAt, let token = sessionToken else { return }
        pendingDrafts[id] = PendingDraft(configuration: configuration, createdAt: createdAt, token: token)
        draftRevision += 1
        let revision = draftRevision
        draftTask?.cancel()
        statusMessage = "正在保存会议资料…"
        draftTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) }
            catch { return }
            guard let self, self.draftRevision == revision else { return }
            self.flushDraft()
            self.scheduleStalenessRefresh()
        }
    }

    private func flushDraft() {
        draftTask?.cancel()
        draftTask = nil
        var attempts = pendingDrafts
        if inputReadable, let id = sessionID, let createdAt = sessionCreatedAt,
           let token = sessionToken {
            attempts[id] = PendingDraft(configuration: configuration, createdAt: createdAt, token: token)
        }
        for (id, pending) in attempts {
            do {
                try store.saveInput(pending.configuration, sessionID: id, createdAt: pending.createdAt, token: pending.token)
                pendingDrafts.removeValue(forKey: id)
                if id == sessionID { statusMessage = "输入资料已保存到本机（背景、模板与 Prompt），不代表纪要生成成功。" }
            } catch {
                pendingDrafts[id] = pending
                report(error)
            }
        }
    }

    private func invalidateConfirmation() {
        if confirmation != nil || isPreparing || isGenerating { cancel() }
    }

    private func finishGeneration() {
        taskID = nil
        generationTask = nil
        isGenerating = false
        progress = ""
    }

    private func observeLifecycle() {
        withObservationTracking {
            _ = stream.activeSession.id
            _ = stream.activeSession.createdAt
            _ = stream.state
            _ = stream.isCleaningUp
            _ = stream.captions
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let id = self.sessionID {
                    if self.stream.activeSession.id != id || !self.sameDate(self.sessionCreatedAt ?? .distantPast, self.stream.activeSession.createdAt) {
                        self.close()
                    } else if !self.streamIsStable {
                        self.cancel()
                        if self.result != nil { self.isStale = true }
                    } else if self.isPresented {
                        self.scheduleStalenessRefresh()
                    }
                }
                self.observeLifecycle()
            }
        }
    }

    private func scheduleStalenessRefresh() {
        refreshTask?.cancel()
        guard let result, let id = sessionID, stream.activeSession.id == id,
              streamIsStable, !isGenerating else { return }
        let captions = stream.captions
        let createdAt = stream.activeSession.createdAt
        let input = configuration
        let speakerNames = stream.activeSession.speakerNames
        refreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(200))
                let worker = Task.detached(priority: .utility) {
                    try TranscriptSnapshot(sessionID: id, sessionCreatedAt: createdAt, captions: captions, configuration: input,
                                          speakerNames: speakerNames)
                }
                let snapshot = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                guard let self, self.sessionID == id, self.configuration == input,
                      self.result == result, self.stream.captions == captions, !self.isGenerating else { return }
                self.isStale = snapshot.fingerprint != result.inputFingerprint
            } catch {
                guard !Task.isCancelled, let self, self.sessionID == id,
                      self.result == result, !self.isGenerating else { return }
                self.isStale = true
            }
        }
    }

    private func sameDate(_ a: Date, _ b: Date) -> Bool {
        floor(a.timeIntervalSince1970) == floor(b.timeIntervalSince1970)
    }

    private func safeMessage(_ error: Error) -> String {
        if let error = error as? MinutesError { return error.localizedDescription }
        if error is CancellationError { return "操作已取消。" }
        return "无法完成会议纪要操作。请检查本地存储或网络后重试；现有转写未被修改。"
    }

    private func report(_ error: Error) { errorMessage = safeMessage(error) }
}
