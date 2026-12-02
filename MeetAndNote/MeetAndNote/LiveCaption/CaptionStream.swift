import AppKit
import Foundation
import OSLog
import QuartzCore

/// Coordinator: spins up two capture sources, two `TranscriptionEngine`s,
/// and merges their caption updates into a single observable timeline the
/// UI binds to. Nothing is recorded to disk; chat history is the only
/// persistence layer.
@MainActor
@Observable
final class CaptionStream {

    enum State: Equatable, Sendable {
        case idle
        case checkingPermissions
        case loadingModel(progress: Double, message: String)
        case starting
        case running
        case stopping
        case error(String)

        var isRunning: Bool {
            if case .running = self { true } else { false }
        }
        var isBusy: Bool {
            switch self {
            case .checkingPermissions, .loadingModel, .starting, .stopping: true
            default: false
            }
        }
    }

    /// SettingsStore is injected after init so we can read the user's
    /// chosen engine + model folder + per-engine API keys at start time.
    private weak var settingsStore: SettingsStore?

    /// History store is also injected post-init; until `attach(...)` runs,
    /// `captions` lives only in memory and no autosave happens. The first
    /// attach also restores `activeSession` from the persisted active id
    /// (or creates a fresh session if none is recorded yet).
    private weak var history: ChatHistoryStore?

    /// Currently-active chat session — receives every caption emitted by
    /// the running engines. Switching sessions via `activate(id:)` or
    /// `newSession()` flushes the previous one to disk first.
    private(set) var activeSession: ChatSession = ChatSession(id: ChatSession.idFormatter.string(from: Date()))

    func attach(settings: SettingsStore, history: ChatHistoryStore) {
        self.settingsStore = settings
        self.history = history
        bootstrapActiveSession()
        // Engines pre-load now if Whisper is the chosen provider. Cloud
        // engines (Deepgram / ElevenLabs) skip this branch entirely.
        preloadWhisperIfNeeded()
        observeEngineSettingChanges()
    }

    // MARK: - Observable state

    enum ErrorRecovery {
        case speechSettings, audioSettings, microphonePermission, screenRecordingPermission
    }

    private(set) var errorRecovery: ErrorRecovery = .speechSettings
    private(set) var isCleaningUp = false
    private(set) var activeMicrophone = false
    private(set) var activeSystemAudio = false
    private(set) var activeEngine: TranscriptionEngineKind = .whisper
    private(set) var state: State = .idle {
        didSet {
            switch state {
            case .running: Log.diagnostics.record(.captureStarted)
            case .idle:
                if case .stopping = oldValue { Log.diagnostics.record(.captureStopped) }
            case .error: Log.diagnostics.record(.captureFailed, level: .error)
            default: break
            }
        }
    }

    var hasPendingSourceChanges: Bool {
        state.isRunning && (
            activeMicrophone != (settingsStore?.captureMicrophone ?? true) ||
            activeSystemAudio != (settingsStore?.captureSystemAudio ?? true)
        )
    }

    func applySourceChanges() async {
        guard state.isRunning else { return }
        await stop()
        await start()
    }
    private(set) var captions: [Caption] = []
    private(set) var elapsedSeconds: TimeInterval = 0
    /// Live RMS levels per source (peak-hold with decay), 0...~1.
    /// Used by the UI VU meters to confirm audio is actually flowing.
    private(set) var micLevel: Float = 0
    private(set) var systemLevel: Float = 0
    let languages: LanguageSettings
    let routing: AudioRoutingSettings

    // MARK: - Internals

    private let log = Log.CaptionStream

    private var micCapture: MicCapture?
    private var systemCapture: SystemCapture?
    private var micEngine: (any TranscriptionEngine)?
    private var systemEngine: (any TranscriptionEngine)?

    private var micPump: Task<Void, Never>?
    private var systemPump: Task<Void, Never>?
    private var micCaptionPump: Task<Void, Never>?
    private var systemCaptionPump: Task<Void, Never>?
    /// Consume engine lifecycle events (reconnect-after-drop, speech
    /// activity heartbeats) so the speaker namespace can be reset and
    /// the boundary surfaced in the timeline, and so the silence task
    /// can tell "engine busy decoding" apart from "speaker stopped".
    private var micEventPump: Task<Void, Never>?
    private var systemEventPump: Task<Void, Never>?
    private var elapsedTask: Task<Void, Never>?
    private var bubbleSilenceTask: Task<Void, Never>?

    /// Last time an engine reported live speech on a source (via
    /// `EngineEvent.speechActivity`). `checkBubbleSilence` treats this as
    /// bubble activity: a slow local decode (Whisper medium can spend
    /// 4–6 s between caption updates) must not be mistaken for the
    /// speaker going silent. Cloud engines never report it — their
    /// caption cadence is high enough that `lastUpdatedAt` alone is a
    /// reliable signal.
    private var lastSpeechActivity: [CaptionSource: Date] = [:]
    /// Polls each engine's `loadStateSnapshot()` every 500 ms while the
    /// stream is running. If an engine transitions to `.failed(_)` after
    /// `prepare()` has already succeeded (e.g. cloud WS keeps getting
    /// kicked by the server because the API key lacks STT permission),
    /// this surfaces the message as `state = .error(_)` so the HUD can
    /// show the real reason instead of staying stuck on "Waiting for
    /// audio" forever.
    private var engineHealthTask: Task<Void, Never>?

    /// Speakerphone bleed guard state, shared with the off-main sample
    /// pumps (see `SpeakerphoneGate` at the bottom of this file for the
    /// mechanics). Thresholds preserved from the inline implementation:
    /// RMS ≥ 0.01 (~ -40 dBFS, a quiet voice over VoIP; background hum
    /// is typically < 0.001) counts as "actively playing", and the mic
    /// stays muted for 450 ms after the last loud system sample — covers
    /// the trailing tail of a word plus the acoustic/Bluetooth delay of
    /// the speaker reaching the mic without clipping the user's reply.
    /// The old 250 ms let the mic re-open between the remote speaker's
    /// words, and those short bleed fragments were transcribed as
    /// "yeah" on the local side.
    private let speakerphoneGate = SpeakerphoneGate(
        rmsThreshold: 0.01,
        holdOffSeconds: 0.45
    )

    /// VU-meter peak accumulator shared with the off-main sample pumps.
    /// The 10 Hz elapsed timer drains it and publishes into
    /// `micLevel` / `systemLevel` — previously every PCM chunk wrote the
    /// observable properties on the main actor (~100 writes/s), and now
    /// the per-chunk path stays off the main thread entirely.
    private let levelMeter = LevelMeter()

    /// How often the detached mic pump re-reads the speakerphone-guard
    /// setting on the main actor. SettingsStore is @MainActor, so a
    /// per-chunk read would reintroduce the hop this pump just shed;
    /// 0.5 s keeps a mid-session toggle effectively live.
    private static let speakerphoneGuardRefreshInterval: CFTimeInterval = 0.5

    /// Normaliser between engine output and `applyCaption`. Reset on stop.
    private let bubbleSplitter = BubbleSplitter()

    /// Shared WhisperKit pipeline owner. The mic and system-audio
    /// WhisperEngines (running AND preloaded) borrow from this pool so
    /// only one copy of the model is resident — see `WhisperKitPool`.
    private let whisperPool = WhisperKitPool()

    private var startedAt: Date?

    /// Image store for the currently-active session. Replaced whenever the
    /// session id changes so deleting legacy image captions removes their PNGs.
    private var imageStore: ChatImageStore?

    // MARK: Whisper preload
    //
    // Whisper model loading takes seconds (small) to ~10 s (medium) on first
    // launch — too slow if we wait until the user clicks Start. Preload
    // happens in the background as soon as we know the engine setting
    // points at Whisper, so a click is instant. If the user has a cloud
    // engine selected (Deepgram / ElevenLabs), `preloadedMicEngine` and
    // `preloadedSystemEngine` stay nil — zero Whisper memory used.
    private var preloadedMicEngine: WhisperEngine?
    private var preloadedSystemEngine: WhisperEngine?
    private var preloadTask: Task<Void, Never>?
    /// Snapshot of the settings the live preloaded engines were built for.
    /// Lets us detect "settings changed → preload is stale → discard".
    private var preloadedConfigKey: WhisperConfigKey?

    /// Everything that, if changed, invalidates a preloaded WhisperEngine.
    private struct WhisperConfigKey: Equatable {
        let model: WhisperModel
        let modelFolderPath: String
        let tokenizerFolderPath: String?
        let vocabularyHint: String
        let captureMic: Bool
        let captureSystem: Bool
    }

    init() {
        self.languages = LanguageSettings()
        self.routing = AudioRoutingSettings()
    }

    // MARK: - Public API

    func toggle() async {
        if state.isRunning {
            await stop()
        } else if !state.isBusy {
            await start()
        }
    }

    func start() async {
        guard !state.isRunning, !state.isBusy, !isCleaningUp else { return }
        errorRecovery = .audioSettings
        activeEngine = settingsStore?.transcriptionEngine ?? .whisper
        // Captions are PRESERVED across Stop/Start cycles — the user wipes
        // them explicitly. Auto-wiping on Start was surprising in practice
        // (user pauses to re-read, then resumes and loses context).
        // Snapshot the mic/system flags at start time so toggling the
        // settings mid-session doesn't half-tear-down the running pipeline.
        let captureMic    = settingsStore?.captureMicrophone  ?? true
        let captureSystem = settingsStore?.captureSystemAudio ?? true

        // Sanity: at least one source must be enabled, otherwise there's
        // nothing to transcribe. Surface a human-readable error instead
        // of silently starting an empty session.
        guard captureMic || captureSystem else {
            state = .error("Both Microphone and System Audio are turned off. Turn at least one on in Settings → Privacy (or via the toggle on the Main HUD) before starting.")
            return
        }

        // Reset the unused side(s) of the UI to a clean zero so the
        // meter doesn't show a stale level from a previous session.
        if !captureMic    { micLevel    = 0 }
        if !captureSystem { systemLevel = 0 }
        // Reset the speaker-bleed gate so the mic doesn't start muted
        // based on a timestamp recorded during a previous Start cycle,
        // and drop any meter peaks left over from the previous session.
        speakerphoneGate.reset()
        levelMeter.reset()

        // 1) Permissions
        state = .checkingPermissions

        if captureMic {
            errorRecovery = .microphonePermission
            let micStatus = await PermissionsCoordinator.requestMic()
            guard micStatus == .granted else {
                state = .error("Microphone access denied. Open System Settings → Privacy & Security → Microphone, or turn off ‘Capture microphone’ in Settings.")
                return
            }
        }

        // Screen Recording is only needed when we actually tap system
        // audio via ScreenCaptureKit. If the user disabled system-audio
        // capture (mic-only session), skip the prompt entirely.
        if captureSystem {
            errorRecovery = .screenRecordingPermission
            let screenProbe = await PermissionsCoordinator.requestScreenRecording()
            guard screenProbe.status == .granted else {
                var lines = [
                    "Screen Recording access denied even though the toggle in System Settings may be on.",
                    "On macOS this can mean TCC has a stale entry for an older build of MeetAndNote.",
                    "",
                    "Fix it from Terminal (one line):",
                    "    tccutil reset ScreenCapture com.sheazuzu.MeetAndNote && tccutil reset Microphone com.sheazuzu.MeetAndNote",
                    "",
                    "Then quit MeetAndNote (⌘Q), relaunch, press Start, accept the fresh prompt, quit again, relaunch."
                ]
                if let detail = screenProbe.underlyingError {
                    lines.append("")
                    lines.append("Underlying error: \(detail)")
                }
                state = .error(lines.joined(separator: "\n"))
                return
            }
        }

        // 2) Engine load. Skip the mic engine entirely when mic is disabled.
        errorRecovery = .speechSettings
        let engineKind = activeEngine
        let model = settingsStore?.whisperModel ?? .small
        let hint = settingsStore?.whisperVocabularyHint ?? ""
        let dgKey = settingsStore?.deepgramAPIKey ?? ""
        let elKey = settingsStore?.elevenLabsAPIKey ?? ""
        let aaiKey = settingsStore?.assemblyAIAPIKey ?? ""
        let sxKey = settingsStore?.sonioxAPIKey ?? ""
        let diarize = settingsStore?.diarizeSpeakers ?? false

        let modelFolder: URL? = settingsStore?.whisperModelFolderURL
        let tokenizerFolder: URL? = settingsStore?.whisperTokenizerFolderURL

        if engineKind == .whisper {
            guard let folder = modelFolder else {
                state = .error("WhisperKit is selected but no model folder is configured. Open Settings → Speech Recognition and choose a model folder.")
                return
            }
            _ = folder
        }

        // Before building anything fresh: if the preload pool has engines
        // that match the current configuration, adopt them and return —
        // their `prepare()` may already be done, so we'll skip the model
        // load entirely below.
        let preloadKey = currentWhisperConfigKey(captureMic: captureMic, captureSystem: captureSystem)
        let adoptedPreload: (mic: WhisperEngine?, system: WhisperEngine?)? = {
            guard engineKind == .whisper,
                  let key = preloadKey,
                  preloadedConfigKey == key else { return nil }
            let micEng    = captureMic    ? preloadedMicEngine    : nil
            let systemEng = captureSystem ? preloadedSystemEngine : nil
            // If the side we actually need wasn't preloaded (e.g. user
            // toggled the flag after the preload ran), fall through to
            // the fresh-build path below instead of adopting a partial.
            if captureMic    && micEng    == nil { return nil }
            if captureSystem && systemEng == nil { return nil }
            return (micEng, systemEng)
        }()

        let makeEngine: (CaptionSource) -> (any TranscriptionEngine)? = { source in
            switch engineKind {
            case .whisper:
                guard let folder = modelFolder else { return nil }
                return WhisperEngine(
                    source: source,
                    model: model,
                    vocabularyHint: hint,
                    modelFolder: folder,
                    tokenizerFolder: tokenizerFolder,
                    settings: self.languages,
                    pool: self.whisperPool
                )
            case .deepgram:
                return DeepgramEngine(source: source, apiKey: dgKey, vocabularyHint: hint, diarize: diarize, settings: self.languages)
            case .elevenlabs:
                return ElevenLabsEngine(source: source, apiKey: elKey, vocabularyHint: hint, diarize: diarize, settings: self.languages)
            case .assemblyai:
                return AssemblyAIEngine(source: source, apiKey: aaiKey, vocabularyHint: hint, settings: self.languages)
            case .soniox:
                return SonioxEngine(source: source, apiKey: sxKey, vocabularyHint: hint, diarize: diarize, settings: self.languages)
            }
        }

        let micEngine: (any TranscriptionEngine)? = {
            if let adopted = adoptedPreload?.mic { return adopted }
            return captureMic ? makeEngine(.microphone) : nil
        }()
        let systemEngine: (any TranscriptionEngine)? = {
            if let adopted = adoptedPreload?.system { return adopted }
            return captureSystem ? makeEngine(.system) : nil
        }()

        // Both-off was rejected up top, so at least one of these must be
        // non-nil. If the user selected an engine we failed to build
        // (e.g. Whisper without a model folder) we surface it here.
        if captureMic    && micEngine    == nil { state = .error("Could not initialise the chosen transcription engine. Check Settings → Speech Recognition."); return }
        if captureSystem && systemEngine == nil { state = .error("Could not initialise the chosen transcription engine. Check Settings → Speech Recognition."); return }

        // Fresh engines = fresh server-side diarization sessions. If this
        // chat already carries speaker labels for a source from a previous
        // engine session, move that source onto a new numbering namespace
        // and mark the boundary in the timeline so nobody assumes label
        // continuity across the restart.
        if micEngine != nil {
            beginSpeakerEpoch(for: .microphone, notice: .transcriptionRestarted)
        }
        if systemEngine != nil {
            beginSpeakerEpoch(for: .system, notice: .transcriptionRestarted)
        }

        if adoptedPreload != nil {
            // Caller owns these now; preload pool is empty until stop().
            preloadedMicEngine = nil
            preloadedSystemEngine = nil
            preloadedConfigKey = nil
            preloadTask?.cancel()
            preloadTask = nil
        }
        self.micEngine = micEngine
        self.systemEngine = systemEngine

        let loadingMessage: String = {
            switch engineKind {
            case .whisper:    return "Loading \(model.displayName)…"
            case .deepgram:   return "Connecting to Deepgram…"
            case .elevenlabs: return "Connecting to ElevenLabs…"
            case .assemblyai: return "Connecting to AssemblyAI…"
            case .soniox:     return "Connecting to Soniox…"
            }
        }()
        state = .loadingModel(progress: 0, message: loadingMessage)

        // Prepare only the engines we actually built. All four combinations
        // (mic+system / mic-only / system-only) are supported.
        if let micEngine, let systemEngine {
            async let micLoad: Void = micEngine.prepare()
            async let systemLoad: Void = systemEngine.prepare()
            _ = await (micLoad, systemLoad)
        } else if let micEngine {
            await micEngine.prepare()
        } else if let systemEngine {
            await systemEngine.prepare()
        }
        if let micEngine, case .failed(let m) = await micEngine.loadStateSnapshot() {
            await teardown()
            state = .error(m)
            return
        }
        if let systemEngine, case .failed(let m) = await systemEngine.loadStateSnapshot() {
            await teardown()
            state = .error(m)
            return
        }

        // 3) Capture
        state = .starting
        let mic: MicCapture? = captureMic ? MicCapture() : nil
        let system: SystemCapture? = captureSystem ? SystemCapture() : nil
        mic?.setPreferredInput(uid: routing.preferredMicUID)
        system?.setPreferredOutput(uid: routing.preferredOutputUID)
        self.micCapture = mic
        self.systemCapture = system

        if let mic {
            do {
                try mic.start()
            } catch {
                await teardown()
                errorRecovery = .audioSettings
                state = .error("Microphone capture failed: \(String(describing: error))")
                return
            }
        }

        if let system {
            do {
                try await system.start()
            } catch {
                await teardown()
                errorRecovery = .screenRecordingPermission
                state = .error("System audio capture failed: \(String(describing: error)). Did you grant Screen Recording and relaunch?")
                return
            }
        }

        startPumps(mic: mic, system: system, micEngine: micEngine, systemEngine: systemEngine)
        startEngineHealthMonitor(micEngine: micEngine, systemEngine: systemEngine)

        let now = Date()
        startedAt = now
        startElapsedTimer(from: now)

        activeMicrophone = captureMic
        activeSystemAudio = captureSystem
        state = .running
        log.info("caption stream started (engine=\(engineKind.rawValue, privacy: .public) mic=\(captureMic, privacy: .public) system=\(captureSystem, privacy: .public))")
    }

    func stop() async {
        guard state.isRunning else { return }
        state = .stopping

        elapsedTask?.cancel()
        elapsedTask = nil

        engineHealthTask?.cancel()
        engineHealthTask = nil

        bubbleSilenceTask?.cancel()
        bubbleSilenceTask = nil
        bubbleSplitter.resetAll()
        lastSpeechActivity.removeAll()

        micCapture?.stop()
        await systemCapture?.stop()

        await micPump?.value
        await systemPump?.value
        micPump = nil
        systemPump = nil

        await micEngine?.close()
        await systemEngine?.close()

        await micCaptionPump?.value
        await systemCaptionPump?.value
        micCaptionPump = nil
        systemCaptionPump = nil

        await micEventPump?.value
        await systemEventPump?.value
        micEventPump = nil
        systemEventPump = nil

        micCapture = nil
        systemCapture = nil
        micEngine = nil
        systemEngine = nil

        startedAt = nil
        activeMicrophone = false
        activeSystemAudio = false
        micLevel = 0
        systemLevel = 0
        levelMeter.reset()
        state = .idle
        log.info("caption stream stopped")

        // Re-prime the Whisper engines (if still configured) so the next
        // Start is instant. No-op when the user is on a cloud engine.
        preloadWhisperIfNeeded()
    }

    /// Saves the current session to history and starts a fresh one.
    /// Pre-creates the session folder so it shows up in the picker even
    /// if the user never adds a caption.
    func newSession() {
        flushNow()
        let now = Date()
        if let history {
            let newID = history.newSessionID(at: now)
            activeSession = ChatSession(id: newID, createdAt: now)
            captions.removeAll()
            resetSpeakerRegistry()
            // Persist the session BEFORE publishing the pointer — a kill
            // in between leaves the previous (valid) pointer instead of a
            // dangling one that would spawn a junk session next launch.
            history.save(activeSession)
            settingsStore?.activeChatID = newID
            imageStore = history.imageStore(forSessionID: newID)
        } else {
            activeSession = ChatSession(id: ChatSession.idFormatter.string(from: now), createdAt: now)
            captions.removeAll()
            resetSpeakerRegistry()
            imageStore = nil
        }
    }

    /// Persists the current session and switches to the one with the
    /// given id. No-op if the id is already active or unknown.
    func activate(sessionID: String) {
        guard sessionID != activeSession.id else { return }
        flushNow()
        guard let history, let loaded = history.load(id: sessionID) else { return }
        activeSession = loaded
        captions = loaded.captions
        loadSpeakerRegistry()
        settingsStore?.activeChatID = sessionID
        imageStore = history.imageStore(forSessionID: sessionID)
    }

    /// Updates the user-editable `title` on the currently-active chat
    /// and persists it. Pass `nil` or whitespace to clear the custom
    /// name and revert the picker to the timestamp id.
    func renameActiveSession(to newTitle: String?) {
        let trimmed = newTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        activeSession.title = (trimmed?.isEmpty == false) ? trimmed : nil
        flushNow()
    }

    /// Renames an arbitrary chat (active or historical). The active
    /// chat is special-cased so the in-memory copy stays in sync with
    /// the on-disk JSON.
    func renameSession(id: String, to newTitle: String?) {
        if id == activeSession.id {
            renameActiveSession(to: newTitle)
        } else {
            history?.rename(id: id, to: newTitle)
        }
    }

    /// In-place set the translation on a caption identified by `id`.
    /// Used by `CaptionTranslator` once an Apple Translation session
    /// returns. No-op if the caption is no longer in the active session
    /// (chat switched between enqueue and completion). Triggers
    /// autosave so the translation persists with the chat history.
    ///
    /// Accept an unchanged prefix while speech continues, but reject results
    /// invalidated by recognition corrections or bubble splitting. Keep the
    /// covered source so even a finalized bubble can request its missing tail.
    @discardableResult
    func setTranslation(_ text: String, sourceText: String, language: Language, forCaptionID id: UUID) -> Bool {
        guard let idx = captions.firstIndex(where: { $0.id == id }) else { return false }
        guard !sourceText.isEmpty, captions[idx].text.hasPrefix(sourceText) else { return false }
        if captions[idx].translationLanguage == language,
           let previous = captions[idx].translatedSourceText,
           previous != sourceText, previous.hasPrefix(sourceText) {
            return false
        }
        captions[idx].translation = text
        captions[idx].translationLanguage = language
        captions[idx].translatedSourceText = sourceText
        markDirty()
        return true
    }

    /// Clears the translation fields on a caption. Used by the Main HUD
    /// "Remove translation" context-menu item. The auto-translator may
    /// re-translate the caption afterwards if Translation is on and the
    /// caption matches the active selection — that's intentional, the
    /// menu only undoes the persisted result, not the auto pipeline's
    /// future behaviour.
    func clearTranslation(forCaptionID id: UUID) {
        guard let idx = captions.firstIndex(where: { $0.id == id }) else { return }
        captions[idx].translation = nil
        captions[idx].translationLanguage = nil
        captions[idx].translatedSourceText = nil
        markDirty()
    }

    /// Removes a caption from the active session. If it carries a
    /// screenshot the PNG file is dropped from `<session>/images/` too —
    /// the user explicitly chose "delete = forget". Best-effort on the
    /// file system: a missing PNG is silently ignored, an I/O error is
    /// logged but does not abort the in-memory removal (otherwise the
    /// caption would resurrect on the next render).
    func deleteCaption(_ id: UUID) {
        guard let idx = captions.firstIndex(where: { $0.id == id }) else { return }
        let cap = captions[idx]
        if let filename = cap.imageFilename, let imageStore {
            do {
                try imageStore.delete(filename: filename)
            } catch {
                log.warning("delete screenshot \(filename, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        captions.remove(at: idx)
        markDirty()
    }

    func dismissError() {
        guard !isCleaningUp else { return }
        if case .error = state { state = .idle }
    }

    // MARK: - History bridge

    private var autosaveTask: Task<Void, Never>?
    /// Hard-deadline companion to `autosaveTask`, armed when the first
    /// unsaved change lands and cancelled by the next `flushNow()`.
    private var autosaveDeadlineTask: Task<Void, Never>?
    /// Timestamp of the first still-unsaved change in the current dirty
    /// window; nil while everything is flushed.
    private var dirtySince: Date?
    private var willTerminateObserver: NSObjectProtocol?

    /// Pending interval between the last caption change and the disk
    /// write. Whisper emits interim updates roughly every 1.2 s on the
    /// `small` model — 1.5 s lets a phrase finalize before the file is
    /// rewritten without losing a long pause halfway through.
    private let autosaveDebounce: TimeInterval = 1.5

    /// Longest a change may sit unsaved. Continuous speech keeps emitting
    /// updates less than `autosaveDebounce` apart, which resets the idle
    /// timer on every change; without this deadline a whole meeting could
    /// stay un-flushed until a pause, and a crash would lose all of it.
    private let autosaveMaxDelay: TimeInterval = 10

    /// Restores the previously-active chat (if any) and registers a
    /// terminate observer so the in-flight session lands on disk when
    /// the user quits the app. Called from `attach(...)` once both the
    /// settings and history stores are wired up.
    private func bootstrapActiveSession() {
        guard let history else { return }

        if let prior = settingsStore?.activeChatID,
           !prior.isEmpty,
           let session = history.load(id: prior) {
            activeSession = session
            captions = session.captions
            loadSpeakerRegistry()
            imageStore = history.imageStore(forSessionID: session.id)
        } else if let latest = history.index.first,
                  let session = history.load(id: latest.id) {
            // Dangling pointer: the previous run updated the pointer but
            // died before the session reached disk (e.g. Xcode Stop in the
            // microseconds between the two steps, or the pointer moving to
            // a session in a fixture directory). Resume the most recent
            // REAL session instead of minting yet another empty one —
            // otherwise every crash-cycle leaks a junk session into the
            // picker.
            activeSession = session
            captions = session.captions
            loadSpeakerRegistry()
            settingsStore?.activeChatID = session.id
            imageStore = history.imageStore(forSessionID: session.id)
        } else {
            // No prior id, it points at a deleted file, AND the history is
            // empty — genuinely first run. Open a fresh session and write
            // it through so the picker has something to show.
            //
            // Order matters: the session hits disk BEFORE the pointer is
            // published, so a kill in between leaves the old (still valid)
            // pointer rather than a dangling one.
            let now = Date()
            let newID = history.newSessionID(at: now)
            activeSession = ChatSession(id: newID, createdAt: now)
            captions.removeAll()
            resetSpeakerRegistry()
            history.save(activeSession)
            settingsStore?.activeChatID = newID
            imageStore = history.imageStore(forSessionID: newID)
        }

        if willTerminateObserver == nil {
            willTerminateObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushNow() }
            }
        }
    }

    /// Schedule a debounced disk write. Multiple calls inside the
    /// debounce window coalesce into a single save — protects the SSD
    /// from one write per Whisper tick during a long monologue. A
    /// separate deadline task guarantees a flush at most
    /// `autosaveMaxDelay` after the FIRST unsaved change, because the
    /// debounce timer alone is reset by every interim update.
    private func markDirty() {
        guard history != nil else { return }
        if dirtySince == nil {
            dirtySince = Date()
            let deadline = autosaveMaxDelay
            autosaveDeadlineTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.flushNow() }
            }
        }
        autosaveTask?.cancel()
        let debounce = autosaveDebounce
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(debounce * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.flushNow() }
        }
    }

    /// Synchronous flush — used by `newSession()`, `activate(_:)`, the
    /// autosave debounce/deadline tasks, and
    /// `NSApplication.willTerminateNotification`. Cancels any pending
    /// timers since this call already wrote the latest state.
    func flushNow() {
        guard let history else { return }
        activeSession.captions = captions
        activeSession.speakerMap = speakerMap.isEmpty ? nil : speakerMap
        activeSession.updatedAt = Date()
        history.save(activeSession)
        autosaveTask?.cancel()
        autosaveTask = nil
        autosaveDeadlineTask?.cancel()
        autosaveDeadlineTask = nil
        dirtySince = nil
    }

    // MARK: - Pumps

    private func startPumps(
        mic: MicCapture?,
        system: SystemCapture?,
        micEngine: (any TranscriptionEngine)?,
        systemEngine: (any TranscriptionEngine)?
    ) {
        if let mic, let micEngine {
            // The sample pumps run DETACHED from the main actor. When they
            // were plain `Task { … }` they inherited CaptionStream's
            // MainActor isolation, so every PCM chunk (~100/s on system
            // audio) hopped onto the main thread before reaching the
            // engine; any main-thread stall (SwiftUI layout, a history
            // autosave) backed the unbounded capture stream up and caption
            // latency grew for the rest of the meeting. Engine ingest is
            // an actor hop and needs no main thread — the only main-actor
            // work left in the loop is the rare error path and a ~2 Hz
            // settings re-read.
            let meter = levelMeter
            let gate = speakerphoneGate
            let settingsRefreshInterval = Self.speakerphoneGuardRefreshInterval
            // Local VAD for cloud engines only: WhisperEngine runs its own
            // gate, double-gating would clip word onsets.
            let useVoiceGate = activeEngine != .whisper
            let gateLog = log
            micPump = Task.detached(priority: .userInitiated) { [weak self] in
                var suppressEnabled = await self?.speakerphoneGuardEnabled() ?? true
                var nextSettingsRefresh = CACurrentMediaTime() + settingsRefreshInterval
                var voiceGate = MicVoiceGate()
                var gateOpenLogged = false
                for await event in mic.events {
                    switch event {
                    case .samples(let s, let rms):
                        // Always record the VU peak so the user can
                        // see the mic is physically listening — even
                        // when samples are about to be dropped by the
                        // speakerphone guard below. (Published on the
                        // main actor by the 10 Hz level timer, not per
                        // chunk.)
                        meter.record(rms, for: .microphone)

                        if CACurrentMediaTime() >= nextSettingsRefresh {
                            nextSettingsRefresh += settingsRefreshInterval
                            suppressEnabled = await self?.speakerphoneGuardEnabled() ?? true
                        }

                        // Speakerphone bleed guard. If the user is on
                        // the loudspeaker, the system-audio tap just
                        // caught something, and we feed these mic
                        // samples to Whisper, the same sentence would
                        // be transcribed twice (once from the real
                        // system tap, once from the mic picking up the
                        // speaker). While the gate's last-loud-sample
                        // timestamp is within its hold-off window of
                        // now, skip the ingest. Harmless with headphones
                        // because the mic never catches speaker output
                        // and the system tap RMS crossings alone don't
                        // correlate with speech leaking into the mic —
                        // but the conservative behaviour there is "mic
                        // pauses briefly during loud system audio" which
                        // the user can disable in Settings → Privacy.
                        //
                        // We feed equivalent SILENCE rather than dropping
                        // the chunk: a hole in the stream splices two
                        // unrelated moments together and the engine reads
                        // the seam as a word. Silence keeps the phrase
                        // timeline continuous and registers as the pause
                        // it actually was.
                        if gate.shouldSuppressMic(enabled: suppressEnabled) {
                            await micEngine.ingest([Float](repeating: 0, count: s.count))
                            continue
                        }

                        // Cloud engines get every mic sample verbatim — room
                        // tone, fan, keyboard and speaker-bleed fragments
                        // read as "yeah" / "mm" to a streaming model, so the
                        // user's bubble fills with words they never said.
                        // Non-speech is replaced with digital silence (same
                        // timeline, nothing for the model to transcribe);
                        // the first ~0.35 s before the gate opens is held
                        // back and flushed on open so word onsets survive.
                        if useVoiceGate {
                            let out = voiceGate.process(s)
                            if voiceGate.isOpen != gateOpenLogged {
                                gateOpenLogged = voiceGate.isOpen
                                gateLog.debug("mic voice gate \(gateOpenLogged ? "open" : "closed", privacy: .public) floor=\(voiceGate.noiseFloor)")
                            }
                            await micEngine.ingest(out)
                        } else {
                            await micEngine.ingest(s)
                        }
                    case .error(let e):
                        await self?.flagError("Microphone error: \(e)")
                        return
                    }
                }
            }
            micCaptionPump = Task { [weak self] in
                for await caption in micEngine.captions {
                    guard let self else { return }
                    let config = self.currentSplitterConfig()
                    let outputs = self.bubbleSplitter.process(caption, config: config)
                    for c in outputs {
                        self.applyCaption(c)
                    }
                }
            }
            micEventPump = Task { [weak self] in
                for await event in micEngine.events {
                    guard let self else { return }
                    self.handleEngineEvent(event, source: .microphone)
                }
            }
        }
        if let system, let systemEngine {
            let meter = levelMeter
            let gate = speakerphoneGate
            systemPump = Task.detached(priority: .userInitiated) { [weak self] in
                for await event in system.events {
                    switch event {
                    case .samples(let s, let rms):
                        meter.record(rms, for: .system)
                        // Mark the system as "actively playing" so the mic
                        // pump drops its concurrent samples. The gate stamps
                        // CACurrentMediaTime (monotonic, not affected by
                        // wall-clock jumps) and lets the mic side decide
                        // the hold-off window.
                        gate.noteSystemActivity(rms: rms)
                        await systemEngine.ingest(s)
                    case .error(let e):
                        await self?.flagError("System audio error: \(e)")
                        return
                    }
                }
            }
            systemCaptionPump = Task { [weak self] in
                for await caption in systemEngine.captions {
                    guard let self else { return }
                    let config = self.currentSplitterConfig()
                    let outputs = self.bubbleSplitter.process(caption, config: config)
                    for c in outputs {
                        self.applyCaption(c)
                    }
                }
            }
            systemEventPump = Task { [weak self] in
                for await event in systemEngine.events {
                    guard let self else { return }
                    self.handleEngineEvent(event, source: .system)
                }
            }
        }

        startBubbleSilenceTask()
    }

    /// Main-actor read of the speakerphone-guard toggle, called by the
    /// detached mic pump at a low cadence (~2 Hz) so a mid-session
    /// Settings change still applies. SettingsStore is @MainActor, so
    /// the pump can't read the toggle per chunk without reintroducing
    /// the main-thread hop this refactor just removed.
    func speakerphoneGuardEnabled() -> Bool {
        settingsStore?.suppressMicWhileSystemPlays ?? true
    }

    private func currentSplitterConfig() -> BubbleSplitter.Config {
        BubbleSplitter.Config(
            maxChars: settingsStore?.bubbleMaxChars ?? SettingsStore.defaultBubbleMaxChars,
            sentenceAware: settingsStore?.bubbleSentenceAware ?? SettingsStore.defaultBubbleSentenceAware
        )
    }

    /// Background loop that finalises an in-flight bubble after
    /// `bubbleSilenceBreakSec` of inactivity. Picks up the slack when an
    /// engine doesn't emit a final fast enough on its own (Whisper waiting
    /// on internal silence detect, ElevenLabs sitting on a long-running
    /// utterance, etc.).
    ///
    /// "Inactivity" means no caption updates AND no engine-reported
    /// speech — see `bubbleShouldClose` and `lastSpeechActivity`.
    ///
    /// Polls four times a second. At the old 1 Hz the worst case was
    /// timeout + 1 s, so a finished sentence could sit open for 3 s with
    /// the default 2 s timeout; the work per tick is two dictionary
    /// lookups, so the finer cadence is free.
    private static let bubbleSilencePollInterval: UInt64 = 250_000_000

    /// Inactivity window applied when the bubble already ends on a
    /// sentence terminator AND the engine called its utterance done.
    /// There is nothing left to wait for in that case — the full timeout
    /// exists for engines that pause mid-sentence.
    private static let sentenceCompleteBreakSec: TimeInterval = 0.8

    private func startBubbleSilenceTask() {
        bubbleSilenceTask?.cancel()
        bubbleSilenceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.bubbleSilencePollInterval)
                if Task.isCancelled { return }
                guard let self else { return }
                self.checkBubbleSilence()
            }
        }
    }

    private func checkBubbleSilence() {
        let threshold = settingsStore?.bubbleSilenceBreakSec ?? SettingsStore.defaultBubbleSilenceBreakSec
        let now = Date()

        for source in [CaptionSource.microphone, CaptionSource.system] {
            guard let live = bubbleSplitter.liveBubble(for: source) else { continue }
            guard Self.bubbleShouldClose(
                lastUpdatedAt: live.lastUpdatedAt,
                lastSpeechActivity: lastSpeechActivity[source],
                sentenceComplete: live.sentenceComplete,
                threshold: threshold,
                now: now
            ) else { continue }
            // Find the live bubble in the array and mark it final. Engine
            // will keep emitting partials under its own id; the splitter
            // forgets the live id so subsequent emits land in a fresh bubble.
            // Searched from the back: the open bubble is the newest one,
            // and a long meeting's array is scanned on every tick.
            if let idx = captions.lastIndex(where: { $0.id == live.id }), !captions[idx].isFinal {
                captions[idx].isFinal = true
                captions[idx].updatedAt = now
                bubbleSplitter.finalize(source: source)
                markDirty()
            }
        }
    }

    /// Pure decision core of `checkBubbleSilence`, split out so the
    /// "speech activity holds the bubble open" rule is unit-testable
    /// without the poll task or a live splitter.
    ///
    /// A bubble closes after `threshold` (shorter when the sentence is
    /// already complete) of NO caption updates AND no engine-reported
    /// speech. A stale `lastUpdatedAt` with fresh speech activity means
    /// the engine is merely busy decoding — Whisper medium sits inside
    /// one `transcribe()` for seconds — and the bubble must stay open,
    /// otherwise every slow decode splits the speaker's sentence across
    /// bubbles.
    static func bubbleShouldClose(
        lastUpdatedAt: Date,
        lastSpeechActivity: Date?,
        sentenceComplete: Bool,
        threshold: TimeInterval,
        now: Date
    ) -> Bool {
        let lastActivity = max(lastUpdatedAt, lastSpeechActivity ?? .distantPast)
        let effective = sentenceComplete
            ? min(threshold, Self.sentenceCompleteBreakSec)
            : threshold
        return now.timeIntervalSince(lastActivity) >= effective
    }

    func applyCaption(_ caption: Caption) {
        var caption = caption
        // Engine speaker indices are per-source; canonicalise onto the
        // chat-global numbering so badge labels/colors are unique per
        // person across the whole chat.
        caption.speaker = canonicalSpeakerIndex(for: caption)
        // Searched from the back: interim updates almost always target the
        // newest bubble, and this runs on every engine emit — a forward
        // scan grows linearly with the length of the meeting.
        if let idx = captions.lastIndex(where: { $0.id == caption.id }) {
            var merged = caption
            let previous = captions[idx]
            if merged.translation == nil,
               merged.language == previous.language,
               let coveredText = previous.translatedSourceText,
               merged.text.hasPrefix(coveredText) {
                merged.translation = previous.translation
                merged.translationLanguage = previous.translationLanguage
                merged.translatedSourceText = coveredText
            }
            captions[idx] = merged
        } else {
            captions.append(caption)
        }
        markDirty()
    }

    // MARK: - Speaker registry

    /// Chat-global diarization speaker registry: `"<source>:<offset index>"`
    /// → global speaker index. Each audio source runs its own engine (and
    /// its own diarization session), so raw indices collide across sources
    /// — "speaker 0" on the microphone and "speaker 0" on system audio are
    /// different people. This map gives every distinct (source, voice)
    /// pair a unique chat-global id so badges, colors and exports identify
    /// a person unambiguously. Persisted on the ChatSession.
    private var speakerMap: [String: Int] = [:]
    private var nextGlobalSpeakerIndex = 0

    /// Per-source engine-session counter. Every new engine session
    /// (network reconnect, Stop→Start, app relaunch on a labelled chat)
    /// restarts server-side diarization from scratch, so its raw indices
    /// can't be linked to the previous session's voices. The counter
    /// offsets raw indices into a fresh key range per session — see
    /// `speakerKeyStride`.
    private var speakerEpoch: [CaptionSource: Int] = [:]

    /// Key-range stride per speaker epoch. Soniox documents up to 15
    /// speakers per session; Deepgram/ElevenLabs are similar in practice.
    /// 32 leaves comfortable headroom so epoch ranges never overlap.
    private static let speakerKeyStride = 32

    /// Maps an engine's per-source speaker index onto the chat-global
    /// index. First sight assigns the next free global id; the mapping is
    /// stable for the rest of the session. nil passes through untouched.
    private func canonicalSpeakerIndex(for caption: Caption) -> Int? {
        guard let raw = caption.speaker else { return nil }
        let epoch = speakerEpoch[caption.source] ?? 0
        let offsetRaw = raw + Self.speakerKeyStride * epoch
        let key = "\(caption.source.rawValue):\(offsetRaw)"
        if let known = speakerMap[key] { return known }
        let assigned = nextGlobalSpeakerIndex
        nextGlobalSpeakerIndex += 1
        speakerMap[key] = assigned
        return assigned
    }

    /// Moves a source onto a fresh speaker-numbering namespace and marks
    /// the boundary in the timeline. Called when a new engine session
    /// starts for a source that already carries speaker labels (network
    /// reconnect via `.streamResumed`, or a Stop→Start cycle): the
    /// engine's diarization restarts from scratch, so its raw indices
    /// cannot be linked to the previous session's people. No-op when the
    /// source has no labels yet — nothing to disclaim, and the fresh
    /// session's numbering starts on a clean slate anyway.
    private func beginSpeakerEpoch(for source: CaptionSource, notice: Caption.Notice) {
        guard speakerMap.keys.contains(where: { $0.hasPrefix("\(source.rawValue):") }) else { return }
        speakerEpoch[source, default: 0] += 1
        // Close any open bubble — the reconnect boundary is also a
        // natural speech boundary.
        bubbleSplitter.finalize(source: source)
        applyCaption(Caption(source: source, text: "", notice: notice))
        log.info("speaker labels reset for \(source.rawValue, privacy: .public) — new diarization session")
    }

    /// Engine lifecycle events, dispatched from the per-source event
    /// pumps. Internal so the wiring is directly testable.
    func handleEngineEvent(_ event: EngineEvent, source: CaptionSource) {
        switch event {
        case .streamResumed:
            beginSpeakerEpoch(for: source, notice: .streamResumed)
        case .speechActivity:
            lastSpeechActivity[source] = Date()
        }
    }

    /// All chat-global speaker ids that have appeared in this session,
    /// sorted ascending. Drives the "rename speakers" UI.
    var knownSpeakerIDs: [Int] {
        Array(Set(speakerMap.values)).sorted()
    }

    /// Display name for a chat-global speaker id, honouring user-assigned
    /// names from the active session; falls back to "Speaker N".
    func speakerDisplayName(_ speakerID: Int) -> String {
        Caption.speakerLabel(id: speakerID, names: activeSession.speakerNames)
            ?? "Speaker \(speakerID + 1)"
    }

    /// Sets a user-facing display name for a chat-global speaker id —
    /// applied retroactively to every bubble, copy, export and meeting
    /// minutes of this chat. Empty/whitespace removes the custom name
    /// (falls back to the default "Speaker N" label).
    func renameSpeaker(_ speakerID: Int, to rawName: String?) {
        let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty {
            activeSession.speakerNames?["\(speakerID)"] = nil
            if activeSession.speakerNames?.isEmpty == true {
                activeSession.speakerNames = nil
            }
        } else {
            if activeSession.speakerNames == nil {
                activeSession.speakerNames = [:]
            }
            activeSession.speakerNames?["\(speakerID)"] = name
        }
        markDirty()
    }

    /// Rebuilds the speaker registry after a session was loaded from disk.
    /// Sessions saved by newer builds carry their map verbatim. Legacy
    /// sessions (no map) stored the raw per-source indices on captions —
    /// those are renumbered chat-globally in first-spoken order and the
    /// in-memory captions rewritten so the whole timeline is consistent;
    /// the next flush persists the normalized values together with the
    /// new map.
    private func loadSpeakerRegistry() {
        if let stored = activeSession.speakerMap, !stored.isEmpty {
            speakerMap = stored
            nextGlobalSpeakerIndex = (stored.values.max() ?? -1) + 1
            return
        }

        let (renumbered, rebuilt) = Caption.renumberSpeakers(captions)
        captions = renumbered
        speakerMap = rebuilt
        // Global ids are assigned densely 0..<count, so the next free id
        // is simply the number of distinct voices seen so far.
        nextGlobalSpeakerIndex = rebuilt.count
        if !rebuilt.isEmpty {
            // Persist the normalized numbering (and the map) so the next
            // load doesn't have to rebuild it.
            markDirty()
        }
    }

    /// Clears the registry for a brand-new chat.
    private func resetSpeakerRegistry() {
        speakerMap = [:]
        nextGlobalSpeakerIndex = 0
    }

    /// Peak-hold + decay, driven at 10 Hz by the elapsed timer. The peaks
    /// the detached pumps accumulated since the last tick are folded in
    /// here — the same "jump to the loudest recent sample, then decay
    /// back" behaviour the per-chunk updateMicLevel/updateSystemLevel
    /// provided, minus the ~100 Hz observable writes on the main actor.
    private func decayLevels() {
        let peaks = levelMeter.drainPeaks()
        // Decays roughly from 1.0 → 0 over ~1 s when no new audio arrives.
        let factor: Float = 0.85
        micLevel = max(micLevel * factor, peaks.mic)
        systemLevel = max(systemLevel * factor, peaks.system)
        if micLevel < 0.0001 { micLevel = 0 }
        if systemLevel < 0.0001 { systemLevel = 0 }
    }

    /// Called from inside the pump tasks (mic/system) when a capture
    /// hits a hard error. Previously this only logged — meaning the HUD
    /// stayed in `.running` while audio silently stopped flowing. Now
    /// it also surfaces the message to the UI state so the user sees
    /// the actual cause (dead mic device, screen-recording revoked
    /// mid-session, etc.).
    private func flagError(_ message: String, recovery: ErrorRecovery = .audioSettings) {
        guard state.isRunning else { return }
        log.error("\(message, privacy: .private)")
        errorRecovery = recovery
        isCleaningUp = true
        state = .error(message)
        Task {
            await teardown()
            isCleaningUp = false
        }
    }

    /// Starts a background task that watches each engine's load state.
    /// If an engine moves to `.failed(_)` while we're `.running` (e.g.
    /// a cloud WS keeps getting kicked and the reconnect loop gave up),
    /// we surface the engine's error message to the HUD and tear down
    /// so the user can act on it.
    private func startEngineHealthMonitor(
        micEngine: (any TranscriptionEngine)?,
        systemEngine: (any TranscriptionEngine)?
    ) {
        engineHealthTask?.cancel()
        engineHealthTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
                guard let self else { return }
                guard self.state.isRunning else { return }

                if let micEngine, case .failed(let m) = await micEngine.loadStateSnapshot() {
                    guard !Task.isCancelled else { return }
                    self.flagError(m, recovery: .speechSettings)
                    return
                }
                if let systemEngine, case .failed(let m) = await systemEngine.loadStateSnapshot() {
                    guard !Task.isCancelled else { return }
                    self.flagError(m, recovery: .speechSettings)
                    return
                }
            }
        }
    }

    private func startElapsedTimer(from start: Date) {
        elapsedTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.elapsedSeconds = Date().timeIntervalSince(start)
                self?.decayLevels()
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    private func teardown() async {
        elapsedTask?.cancel()
        elapsedTask = nil
        micPump?.cancel()
        systemPump?.cancel()
        micCaptionPump?.cancel()
        systemCaptionPump?.cancel()
        micEventPump?.cancel()
        systemEventPump?.cancel()
        activeMicrophone = false
        activeSystemAudio = false
        micLevel = 0
        systemLevel = 0
        levelMeter.reset()
        startedAt = nil
        bubbleSilenceTask?.cancel()
        bubbleSilenceTask = nil
        engineHealthTask?.cancel()
        engineHealthTask = nil
        bubbleSplitter.resetAll()
        micCapture?.stop()
        await systemCapture?.stop()
        micCapture = nil
        systemCapture = nil
        await micEngine?.close()
        await systemEngine?.close()
        await micPump?.value
        await systemPump?.value
        await micCaptionPump?.value
        await systemCaptionPump?.value
        micPump = nil
        systemPump = nil
        micCaptionPump = nil
        systemCaptionPump = nil
        await micEventPump?.value
        await systemEventPump?.value
        micEventPump = nil
        systemEventPump = nil
        micEngine = nil
        systemEngine = nil
        micLevel = 0
        systemLevel = 0
    }

    // MARK: - Whisper preload

    /// Builds the snapshot of Whisper-relevant settings that drives the
    /// "is the preload still valid?" comparison. Returns nil if the user
    /// hasn't picked Whisper or hasn't pointed at a model folder yet
    /// (no preload to do).
    private func currentWhisperConfigKey(captureMic: Bool, captureSystem: Bool) -> WhisperConfigKey? {
        guard let s = settingsStore,
              s.transcriptionEngine == .whisper,
              let folder = s.whisperModelFolderURL else { return nil }
        // Nothing to preload if both sides are off; caller handles the
        // "refuse to start" error.
        guard captureMic || captureSystem else { return nil }
        return WhisperConfigKey(
            model: s.whisperModel,
            modelFolderPath: folder.path,
            tokenizerFolderPath: s.whisperTokenizerFolderURL?.path,
            vocabularyHint: s.whisperVocabularyHint,
            captureMic: captureMic,
            captureSystem: captureSystem
        )
    }

    /// Build (or rebuild) the preloaded WhisperEngines in the background.
    /// Idempotent: if a preload matching the current settings already
    /// exists, no work happens. If settings changed, the old preload is
    /// discarded (its model is released by ARC) and a fresh pair is
    /// prepared.
    private func preloadWhisperIfNeeded() {
        // Don't preload while a stream is running — the running engines
        // already hold the model; the preload would double the footprint.
        guard !state.isRunning, !state.isBusy else { return }

        let captureMic    = settingsStore?.captureMicrophone  ?? true
        let captureSystem = settingsStore?.captureSystemAudio ?? true
        let newKey = currentWhisperConfigKey(captureMic: captureMic, captureSystem: captureSystem)

        if newKey == nil {
            // User is on a cloud engine (or has both sources off) — make
            // sure nothing is held.
            preloadTask?.cancel()
            preloadTask = nil
            if preloadedMicEngine != nil || preloadedSystemEngine != nil {
                let mic = preloadedMicEngine
                let system = preloadedSystemEngine
                preloadedMicEngine = nil
                preloadedSystemEngine = nil
                preloadedConfigKey = nil
                Task {
                    await mic?.close()
                    await system?.close()
                }
                log.info("whisper preload released (engine != whisper or no sources)")
            }
            return
        }

        if preloadedConfigKey == newKey {
            // Already preloaded for this exact config.
            return
        }

        // Configuration changed — drop old, build new.
        let oldMic = preloadedMicEngine
        let oldSystem = preloadedSystemEngine
        preloadedMicEngine = nil
        preloadedSystemEngine = nil
        preloadTask?.cancel()
        if oldMic != nil || oldSystem != nil {
            Task {
                await oldMic?.close()
                await oldSystem?.close()
            }
        }

        guard let s = settingsStore, let folder = s.whisperModelFolderURL else { return }
        let model = s.whisperModel
        let hint = s.whisperVocabularyHint
        let tokenizerFolder = s.whisperTokenizerFolderURL
        let willCaptureMic    = captureMic
        let willCaptureSystem = captureSystem

        let mic: WhisperEngine? = willCaptureMic ? WhisperEngine(
            source: .microphone,
            model: model,
            vocabularyHint: hint,
            modelFolder: folder,
            tokenizerFolder: tokenizerFolder,
            settings: languages,
            pool: whisperPool
        ) : nil
        let system: WhisperEngine? = willCaptureSystem ? WhisperEngine(
            source: .system,
            model: model,
            vocabularyHint: hint,
            modelFolder: folder,
            tokenizerFolder: tokenizerFolder,
            settings: languages,
            pool: whisperPool
        ) : nil

        preloadedMicEngine = mic
        preloadedSystemEngine = system
        preloadedConfigKey = newKey

        let preloadKey = newKey
        log.info("whisper preload starting (model=\(model.rawValue, privacy: .public), mic=\(willCaptureMic, privacy: .public), system=\(willCaptureSystem, privacy: .public))")
        preloadTask = Task { [weak self] in
            // Both `prepare()` calls run concurrently — the model files
            // are the same so disk cache warms once.
            if let mic, let system {
                async let micLoad: Void = mic.prepare()
                async let systemLoad: Void = system.prepare()
                _ = await (micLoad, systemLoad)
            } else if let mic {
                await mic.prepare()
            } else if let system {
                await system.prepare()
            }
            guard let self else { return }
            // Sanity: if settings flipped while we were preparing, our
            // result is stale — drop it. `preloadedConfigKey == nil` means
            // someone discarded us mid-flight too.
            if self.preloadedConfigKey != preloadKey {
                Task {
                    await mic?.close()
                    await system?.close()
                }
            } else {
                self.log.info("whisper preload ready")
            }
        }
    }

    /// Re-runs `preloadWhisperIfNeeded()` whenever any Whisper-relevant
    /// setting changes (engine kind, model, model folder, etc.). Re-arms
    /// itself after each fire to keep listening.
    private func observeEngineSettingChanges() {
        withObservationTracking { [weak self] in
            guard let self, let s = self.settingsStore else { return }
            _ = s.transcriptionEngine
            _ = s.whisperModel
            _ = s.whisperModelFolderPath
            _ = s.whisperTokenizerFolderPath
            _ = s.whisperVocabularyHint
            _ = s.captureMicrophone
            _ = s.captureSystemAudio
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.preloadWhisperIfNeeded()
                self?.observeEngineSettingChanges()
            }
        }
    }
}

// MARK: - Off-main audio plumbing

/// Lock-guarded VU-meter peak accumulator. The detached sample pumps
/// (writers — one call per PCM chunk, up to ~100 Hz on system audio)
/// record per-chunk RMS peaks; the main actor's 10 Hz elapsed timer
/// drains them into the observable `micLevel` / `systemLevel`
/// properties. Keeping this state off the @MainActor `CaptionStream` is
/// what lets the PCM path skip the main thread entirely.
private nonisolated final class LevelMeter: @unchecked Sendable {

    private let lock = NSLock()
    private var micPeak: Float = 0
    private var systemPeak: Float = 0

    func record(_ rms: Float, for source: CaptionSource) {
        guard rms.isFinite, rms > 0 else { return }
        lock.lock()
        switch source {
        case .microphone: if rms > micPeak { micPeak = rms }
        case .system:     if rms > systemPeak { systemPeak = rms }
        }
        lock.unlock()
    }

    /// Returns the peaks accumulated since the last drain and resets them.
    func drainPeaks() -> (mic: Float, system: Float) {
        lock.lock()
        defer { lock.unlock() }
        let peaks = (micPeak, systemPeak)
        micPeak = 0
        systemPeak = 0
        return peaks
    }

    func reset() {
        lock.lock()
        micPeak = 0
        systemPeak = 0
        lock.unlock()
    }
}

/// Speakerphone bleed guard shared between the two detached sample
/// pumps: the system pump stamps the time of the last loud sample, the
/// mic pump decides whether to drop its current chunk. The full
/// rationale lives in the mic pump's comment; the thresholds are chosen
/// by `CaptionStream` at construction.
private nonisolated final class SpeakerphoneGate: @unchecked Sendable {

    private let lock = NSLock()
    private var lastSystemAudioTime: CFTimeInterval = 0
    private let rmsThreshold: Float
    private let holdOffSeconds: CFTimeInterval

    init(rmsThreshold: Float, holdOffSeconds: CFTimeInterval) {
        self.rmsThreshold = rmsThreshold
        self.holdOffSeconds = holdOffSeconds
    }

    /// Called by the system pump with each chunk's RMS. Below the
    /// threshold the system counts as silent (background hum from the
    /// output device is typically < 0.001) and the timestamp is left
    /// untouched so it can age out.
    func noteSystemActivity(rms: Float) {
        guard rms >= rmsThreshold else { return }
        lock.lock()
        lastSystemAudioTime = CACurrentMediaTime()
        lock.unlock()
    }

    /// Called by the mic pump per chunk. `CACurrentMediaTime` is
    /// monotonic (unaffected by wall-clock jumps), so the hold-off
    /// window can't be distorted by an NTP step mid-meeting.
    func shouldSuppressMic(enabled: Bool) -> Bool {
        guard enabled else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard lastSystemAudioTime > 0 else { return false }
        return (CACurrentMediaTime() - lastSystemAudioTime) < holdOffSeconds
    }

    func reset() {
        lock.lock()
        lastSystemAudioTime = 0
        lock.unlock()
    }
}
