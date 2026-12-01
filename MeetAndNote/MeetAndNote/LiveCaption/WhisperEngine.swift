import Accelerate
import Foundation
import OSLog
import WhisperKit

/// Owns ONE WhisperKit pipeline and turns a stream of 16 kHz mono Float32 PCM
/// chunks into a stream of Caption updates.
///
/// Streaming strategy:
///   - We keep a rolling Float buffer of the "current phrase".
///   - `ingest` only appends and evaluates triggers; decoding runs in a
///     single background task so capture never waits on Whisper.
///   - Periodically we re-decode the whole buffer and emit an interim
///     Caption (re-using the same id, so the UI updates one bubble in place).
///     Cadence starts per-model and then adapts to the decode cost we
///     actually measure — see `effectiveStepSamples`.
///   - Speech / silence comes from an energy gate with an adaptive noise
///     floor and hysteresis (see the VAD section), not a fixed threshold.
///   - Three triggers finalize the bubble and start a new one:
///       * Silence: ~1 s of silence (short blips don't restart the count).
///       * Punctuation: an interim decode whose text already ends in
///         `.`/`?`/`!`/`…`/`。`/`？`/`！`, whose window is >= 1.5 s, AND
///         which already trails >= 0.25 s into silence. Whisper dots
///         nearly every truncated English fragment, so the terminator
///         alone is not proof of a sentence end — the speaker's actual
///         pause is. Without the pause requirement the cut lands at the
///         window boundary, which is mid-sentence and often mid-word.
///       * Max length: see the per-model values below.
///     On finalize we drop only the audio we actually looked at; samples
///     that arrived in `phraseBuffer` AFTER the window stay as the head of
///     the next phrase, so we don't lose the start of the next sentence.
///   - Hallucination control: pre-roll so onsets aren't clipped, trailing
///     silence trimmed off the decode input, and a confidence gate on the
///     returned segments (see `lowConfidenceReason`).
///
/// One instance per source: `CaptionStream` owns one for the microphone
/// and one for system audio. Both share a single WhisperKit pipeline
/// through `WhisperKitPool` (one copy of the model in memory, decodes
/// serialized across sources) — see the pool at the bottom of this file.
enum WhisperEngineError: Error {
    case notReady
    case loadFailed(underlying: Error)
}

/// Which Whisper checkpoint to load.
///
/// `small` is fast (~500 MB) and fine for everyday speech; `medium`
/// (~1.5 GB) is markedly more accurate on technical jargon and non-
/// native accents. On Apple Silicon (M2 Pro and up) `medium` runs in
/// real time on the ANE without breaking a sweat.
nonisolated enum WhisperModel: String, Sendable, Codable, CaseIterable, Identifiable {
    case small
    case medium

    var id: String { rawValue }

    /// Subdirectory name within the WhisperKit model layout.
    var modelName: String {
        switch self {
        case .small:  return "openai_whisper-small"
        case .medium: return "openai_whisper-medium"
        }
    }

    /// Folder name for the tokenizer / config files (separate upstream repo).
    var tokenizerRepo: String {
        switch self {
        case .small:  return "whisper-small"
        case .medium: return "whisper-medium"
        }
    }

    /// Approximate on-disk size for UI hints.
    var displaySize: String {
        switch self {
        case .small:  return "~500 MB"
        case .medium: return "~1.5 GB"
        }
    }

    var displayName: String {
        switch self {
        case .small:  return "Whisper-small"
        case .medium: return "Whisper-medium"
        }
    }
}

actor WhisperEngine: TranscriptionEngine {

    static let supportedLanguages: [Language] = Language.allCases

    private let log = Log.WhisperEngine

    private let source: CaptionSource
    private let model: WhisperModel
    private let modelName: String      // resolved from model.modelName
    private let vocabularyHint: String
    /// User-configured local model folder. Required — no auto-download.
    private let modelFolder: URL
    /// User-configured tokenizer folder. Required when the chosen model
    /// doesn't carry tokenizer files alongside its weights.
    private let tokenizerFolder: URL?
    private weak var settings: LanguageSettings?
    /// Shared model pool — see `WhisperKitPool` at the bottom of this file.
    private let whisperPool: WhisperKitPool

    /// Lazily-tokenized vocabulary hint, fed to Whisper as `promptTokens`.
    /// Computed once after the pipe loads and re-used on every decode.
    private var promptTokensCache: [Int]?
    /// Same as `promptTokensCache`, prefixed with a punctuated Simplified
    /// Chinese sentence. Whisper mirrors the style of its prompt; without
    /// it, Mandarin output frequently has no punctuation at all (so
    /// sentence-end detection never fires) or drifts into Traditional.
    /// Only used when the language is locked to `zh`.
    private var chinesePromptTokensCache: [Int]?
    private static let chineseStylePrompt = "以下是普通话的句子，使用简体中文，并带有正确的标点符号。"

    /// Lease on the shared WhisperKit pipeline (see `whisperPool`). nil
    /// until `prepare()` succeeds and after `close()`.
    private var lease: WhisperKitLease?
    /// Set by `close()`; a `prepare()` that races a late `close()` releases
    /// its fresh lease instead of pinning the shared model forever.
    private var isClosed = false
    private var loadState: WhisperLoadState = .idle

    // Output stream of caption updates.
    nonisolated let captions: AsyncStream<Caption>
    private let captionContinuation: AsyncStream<Caption>.Continuation

    // Lifecycle events: speech-activity heartbeats while the VAD gate is
    // open (see `ingest`). The protocol extension's finished-by-default
    // stream is replaced by a live one here.
    nonisolated let events: AsyncStream<EngineEvent>
    private let eventContinuation: AsyncStream<EngineEvent>.Continuation

    // Streaming buffer state.
    private static let sampleRate: Float = 16_000
    private static let silenceFinalizeSamples = Int(sampleRate * 1.0)   // 1 s of silence = end of phrase
    // Don't punctuation-finalize tiny fragments: wait until the buffer is
    // at least this long. Below this threshold a sentence-terminator is more
    // likely a transient Whisper artefact than a real end-of-thought.
    private static let minPunctuationFinalizeSamples = Int(sampleRate * 1.5)
    // Punctuation-finalize ALSO requires this much trailing silence in the
    // buffer. Whisper decorates nearly every English fragment with a ".",
    // so a terminator on a mid-sentence window is common — a real sentence
    // end coincides with the speaker actually pausing. Without the gate a
    // step decode that happens to straddle a period finalizes mid-sentence
    // and the window boundary (often mid-WORD) becomes the caption cut.
    private static let minPunctuationFinalizeSilenceSamples = Int(sampleRate * 0.25)
    // Whisper hallucinates on tiny buffers (~0.3–0.7 s) — usually emitting
    // a single comma, period, or random word. Two guards:
    //   * silence-finalize is suppressed below `minDecodeSamples` (we drop
    //     the buffer instead of decoding garbage),
    //   * after a punctuation-finalize, anything shorter than `minTailSamples`
    //     left in the buffer is junk — discard it instead of carrying over.
    private static let minDecodeSamples = Int(sampleRate * 0.7)
    private static let minTailSamples   = Int(sampleRate * 0.3)

    // Per-model timing. Whisper internally pads input to its 30-second
    // window before running the AudioEncoder, so each `transcribe()` call
    // has a roughly constant wall-clock cost regardless of input length.
    // Measured on M2 Pro: ~200 ms for `small`, ~4.6 s for `medium`.
    //
    // If we re-decode every 1.2 s on `medium`, we generate work at 4× real
    // time and the buffer never drains — the phrase grows to `maxPhrase`
    // each time and Whisper hallucinates ("and", ",") because we keep
    // feeding it the same audio. So we slow down interim re-decodes for
    // the heavier model and let phrases run longer before force-finalize.
    private let decodeStepSamples: Int
    private let maxPhraseSamples: Int
    /// `decodeStepSamples` raised to whatever the machine actually manages
    /// (see `noteDecodeCost`). The hard-coded per-model numbers are a
    /// starting guess; an M1 Air and an M4 Max are an order of magnitude
    /// apart and a step shorter than the decode cost means every bubble
    /// lands later than the one before it.
    private var effectiveStepSamples: Int
    /// Smoothed wall-clock cost of one `transcribe()` call.
    private var decodeCostEMA: TimeInterval = 0

    private var phraseBuffer: [Float] = []
    private var samplesSinceLastDecode = 0
    private var silenceRunSamples = 0
    private var currentCaptionId: UUID?
    private var phraseStartedAt: Date?
    private var decodeInFlight = false
    /// The single background decode. `ingest` never awaits it, so capture
    /// pumps keep draining audio while Whisper runs (medium takes seconds
    /// per call; awaiting it made the unbounded capture streams back up
    /// and every subsequent decode start later and later).
    private var decodeTask: Task<Void, Never>?
    /// Bumped by `reset()`; a decode that started under an older
    /// generation drops its result instead of touching the new state.
    private var generation = 0
    /// Language settled on for the phrase currently in the buffer. Whisper
    /// re-runs detection on every interim decode otherwise, which costs an
    /// extra pass and lets the label (and therefore the prompt and the
    /// output script) flip in the middle of one sentence.
    private var phraseLanguage: String?
    /// Whisper's encoder window is 30 s; anything longer is split into
    /// multiple windows (= multiple full-cost passes). Never hand it more
    /// than this in one decode, even if the buffer backed up.
    private static let maxSnapshotSamples = Int(sampleRate * 28)

    init(
        source: CaptionSource,
        model: WhisperModel,
        vocabularyHint: String = "",
        modelFolder: URL,
        tokenizerFolder: URL?,
        settings: LanguageSettings,
        pool: WhisperKitPool
    ) {
        self.source = source
        self.model = model
        self.modelName = model.modelName
        self.vocabularyHint = vocabularyHint
        self.modelFolder = modelFolder
        self.tokenizerFolder = tokenizerFolder
        self.settings = settings
        self.whisperPool = pool

        switch model {
        case .small:
            // Lightweight: ~200 ms decode → can comfortably re-decode every
            // 1.2 s and force-finalize at 7 s without falling behind.
            self.decodeStepSamples = Int(Self.sampleRate * 1.2)
            self.maxPhraseSamples  = Int(Self.sampleRate * 7)
        case .medium:
            // Heavy: ~4.6 s decode wall-clock per call on M2 Pro. Re-decoding
            // every 1.2 s would queue work faster than it drains; instead
            // we re-decode every 3.5 s and let phrases run up to 15 s so a
            // single decode at the cap completes within real time.
            self.decodeStepSamples = Int(Self.sampleRate * 3.5)
            self.maxPhraseSamples  = Int(Self.sampleRate * 15)
        }
        self.effectiveStepSamples = self.decodeStepSamples

        var localContinuation: AsyncStream<Caption>.Continuation!
        self.captions = AsyncStream(Caption.self, bufferingPolicy: .unbounded) { c in
            localContinuation = c
        }
        self.captionContinuation = localContinuation

        var localEventContinuation: AsyncStream<EngineEvent>.Continuation!
        self.events = AsyncStream(EngineEvent.self, bufferingPolicy: .unbounded) { c in
            localEventContinuation = c
        }
        self.eventContinuation = localEventContinuation
    }

    // MARK: - Lifecycle

    func loadStateSnapshot() -> WhisperLoadState { loadState }

    /// Load the model strictly from the user-supplied local folder. We do
    /// NOT auto-download — partial-download corruption is reproducible and
    /// the user owns model management here. The actual WhisperKit instance
    /// is lent by the shared pool: a second engine asking for the same
    /// config awaits the same load instead of paying it again.
    func prepare() async {
        guard !isClosed, lease == nil else { return }

        loadState = .loading(progress: 0, message: "Loading \(modelName)…")

        let folderPath = modelFolder.path
        guard Self.modelLooksComplete(at: folderPath) else {
            let msg = "Model folder is missing required files. Expected a WhisperKit-compatible layout under \(folderPath)."
            loadState = .failed(msg)
            log.error("\(msg, privacy: .public)")
            return
        }

        let tokenizerURL = tokenizerFolder
        if let url = tokenizerURL, !Self.tokenizerLooksComplete(at: url.path) {
            let msg = "Tokenizer folder is missing required files (tokenizer.json / tokenizer_config.json / config.json) at \(url.path)."
            loadState = .failed(msg)
            log.error("\(msg, privacy: .public)")
            return
        }

        do {
            let newLease = try await whisperPool.acquire(
                model: modelName,
                modelFolder: folderPath,
                tokenizerFolder: tokenizerURL?.path
            )
            if isClosed {
                // close() beat us to it — don't adopt the lease or the
                // shared model stays pinned until the pool is torn down.
                await newLease.release()
                return
            }
            self.lease = newLease
            // Encode the vocabulary hint once so we can re-use the tokens
            // on every subsequent decode.
            await tokenizeVocabularyHint()
            loadState = .ready
            log.info("whisper engine ready (\(self.modelName, privacy: .public)) for \(self.source.rawValue, privacy: .public); promptTokens=\(self.promptTokensCache?.count ?? 0)")
        } catch {
            loadState = .failed("Failed to load \(modelName): \(error.localizedDescription)")
            log.error("whisper load failed: \(error.localizedDescription)")
        }
    }

    /// Best-effort encode of the vocabulary hint into Whisper token ids.
    /// If the WhisperKit tokenizer surface area changes between versions,
    /// we silently fall back to no prompt — Whisper still works, just
    /// without the bias. We never want this to crash startup.
    private func tokenizeVocabularyHint() async {
        guard let lease else {
            promptTokensCache = nil
            chinesePromptTokensCache = nil
            return
        }
        let hint = vocabularyHint.trimmingCharacters(in: .whitespacesAndNewlines)
        // Guard against absurd lengths — long hints push out useful context.
        let maxPromptTokens = 224
        if hint.isEmpty {
            promptTokensCache = nil
        } else if let tokens = await lease.encodePrompt(text: " " + hint) {
            promptTokensCache = Array(tokens.prefix(maxPromptTokens))
        } else {
            log.notice("vocabulary hint set but tokenizer unavailable; skipping prompt tokens")
            promptTokensCache = nil
        }
        let zhPrompt = hint.isEmpty
            ? Self.chineseStylePrompt
            : Self.chineseStylePrompt + hint
        if let zhTokens = await lease.encodePrompt(text: " " + zhPrompt) {
            chinesePromptTokensCache = Array(zhTokens.prefix(maxPromptTokens))
        } else {
            chinesePromptTokensCache = nil
        }
    }

    /// Prompt tokens for the current decode, chosen by the locked language.
    private func promptTokens(forLanguage language: String?) -> [Int]? {
        if language == Language.zh.whisperCode, let zh = chinesePromptTokensCache {
            return zh
        }
        return promptTokensCache
    }

    /// Heuristic: every required `.mlmodelc/weights/weight.bin` exists and is non-empty.
    private static func modelLooksComplete(at folder: String) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder) else { return false }
        let required = ["MelSpectrogram", "AudioEncoder", "TextDecoder"]
        for component in required {
            let weight = "\(folder)/\(component).mlmodelc/weights/weight.bin"
            guard fm.fileExists(atPath: weight) else { return false }
            if let attrs = try? fm.attributesOfItem(atPath: weight),
               let size = attrs[.size] as? NSNumber, size.intValue > 0 {
                continue
            }
            return false
        }
        return true
    }

    /// Bare minimum the tokenizer loader walks looking for.
    private static func tokenizerLooksComplete(at folder: String) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder) else { return false }
        let required = ["tokenizer.json", "tokenizer_config.json", "config.json"]
        return required.allSatisfy { fm.fileExists(atPath: "\(folder)/\($0)") }
    }

    /// Reset internal phrase state without unloading the model. Called on session stop.
    func reset() {
        generation &+= 1
        decodeTask?.cancel()
        phraseBuffer.removeAll(keepingCapacity: false)
        preRoll.removeAll(keepingCapacity: false)
        samplesSinceLastDecode = 0
        silenceRunSamples = 0
        silenceBlipSamples = 0
        gateOpen = false
        currentCaptionId = nil
        phraseStartedAt = nil
        phraseLanguage = nil
        lastSpeechActivityAt = nil
    }

    func close() {
        isClosed = true
        generation &+= 1
        decodeTask?.cancel()
        decodeTask = nil
        if let lease = self.lease {
            self.lease = nil
            // Fire-and-forget: release() is an actor hop and close() must
            // stay synchronous. The pool is reference-counted, so the
            // model stays resident while any other engine still holds a
            // lease and is dropped when the last one closes.
            Task { await lease.release() }
        }
        captionContinuation.finish()
        eventContinuation.finish()
    }

    deinit {
        // Best effort: close() is the sanctioned teardown, but a dropped
        // engine shouldn't pin the shared model in the pool forever.
        if let lease = self.lease {
            Task { await lease.release() }
        }
    }

    // MARK: - VAD
    //
    // Energy gate with an adaptive noise floor. A fixed threshold can't
    // work here: room tone, a fan or a laptop under load sits around
    // 0.002–0.01 RMS, well above the 0.001 we used to compare against, so
    // "1 s of silence" never happened and every phrase ran to the
    // max-length cap instead of ending on the speaker's pause. Instead we
    // track the floor of the room and ask speech to stand clearly above
    // it, with separate onset / release levels so the quiet tail of a word
    // doesn't slam the gate shut mid-sentence.

    /// Digital silence — a muted device, or the silence the mic pump
    /// injects while the speakerphone guard is ducking.
    private static let absoluteSilenceRMS: Float = 0.0008
    /// Ceiling on the tracked floor, so a noisy room can never push the
    /// onset level above normal speech.
    private static let noiseFloorCeiling: Float = 0.02
    /// Speech must exceed floor × this to OPEN the gate…
    private static let speechOnsetFactor: Float = 3.0
    /// …and only has to stay above floor × this to HOLD it open.
    private static let speechReleaseFactor: Float = 1.6
    /// Multiplicative leak that lets the floor drift up when the room
    /// genuinely gets noisier. Deliberately tiny (~+0.35 %/s at our chunk
    /// rate): the floor must not be able to follow a long monologue up and
    /// start reading quiet speech as noise. A single quiet chunk pulls it
    /// straight back down, because tracking is `min`-based.
    private static let noiseFloorLeak: Float = 1.0003
    /// A lone noisy chunk (keyboard, chair, breath) inside a pause must
    /// not restart the silence countdown — only this much continuous
    /// speech-level audio does.
    private static let silenceBlipToleranceSamples = Int(sampleRate * 0.15)
    /// Audio retained from before the gate opened, prepended to the phrase
    /// so the onset of the first word isn't clipped off. Without it the
    /// weak start of a word (s/f/h, a breathy first syllable) is missing
    /// and Whisper guesses the whole word.
    private static let preRollSamples = Int(sampleRate * 0.25)
    /// Trailing silence left on the audio we hand to Whisper. A long
    /// silent tail is the single most reliable way to make the model
    /// invent text ("Thank you.", a repeated clause, a subtitle credit),
    /// so we trim down to just enough for the sentence to sound finished.
    private static let keepTrailingSilenceSamples = Int(sampleRate * 0.2)

    private var noiseFloor: Float = 0.002
    private var gateOpen = false
    private var silenceBlipSamples = 0
    private var preRoll: [Float] = []

    // First-call-only diagnostic state.
    private var firstChunkLogged = false
    private var maxRMSObserved: Float = 0
    private var ingestCount: Int = 0

    /// Throttle for `EngineEvent.speechActivity` heartbeats — the capture
    /// pumps feed us ~100 chunks/s; the coordinator only needs ~2 Hz.
    private static let speechActivityInterval: TimeInterval = 0.5
    private var lastSpeechActivityAt: Date?

    /// Tell the coordinator the speaker is still talking while we're busy
    /// decoding. Whisper medium spends seconds inside one `transcribe()`,
    /// so caption updates alone can't tell "speaker paused" apart from
    /// "engine busy" — without this heartbeat the coordinator's silence
    /// task closes the bubble mid-sentence while the person is speaking.
    private func yieldSpeechActivity() {
        let now = Date()
        if let last = lastSpeechActivityAt,
           now.timeIntervalSince(last) < Self.speechActivityInterval {
            return
        }
        lastSpeechActivityAt = now
        eventContinuation.yield(.speechActivity)
    }

    /// Hysteresis gate: `true` while we believe this chunk carries speech.
    private func classify(_ energy: Float) -> Bool {
        let onset = max(Self.absoluteSilenceRMS * 3, noiseFloor * Self.speechOnsetFactor)
        let release = max(Self.absoluteSilenceRMS * 2, noiseFloor * Self.speechReleaseFactor)
        gateOpen = gateOpen ? energy >= release : energy >= onset
        return gateOpen
    }

    /// `min`-based floor tracking: any quiet chunk drops the floor
    /// immediately, while only the slow leak above can raise it. Safe to
    /// call on speech chunks too — their energy is far above the floor, so
    /// `min` ignores them.
    ///
    /// Digital silence (a muted device, or the zeros the speakerphone
    /// guard injects while system audio plays) is NOT room noise and must
    /// not participate: it would pin the floor at the lower clamp, and
    /// once the room tone (typically 0.002–0.01) comes back it would all
    /// read as speech above the gate — the exact failure the floor exists
    /// to prevent.
    private func adaptNoiseFloor(to energy: Float) {
        guard energy >= Self.absoluteSilenceRMS else { return }
        let tracked = min(energy, noiseFloor * Self.noiseFloorLeak)
        noiseFloor = min(max(tracked, Self.absoluteSilenceRMS), Self.noiseFloorCeiling)
    }

    /// Rolling window of the most recent pre-gate audio.
    private func rememberPreRoll(_ samples: [Float]) {
        preRoll.append(contentsOf: samples)
        if preRoll.count > Self.preRollSamples {
            preRoll.removeFirst(preRoll.count - Self.preRollSamples)
        }
    }

    // MARK: - Streaming

    /// Feed a chunk of 16 kHz mono Float32 samples. Appends to the phrase
    /// buffer and evaluates the decode triggers — never waits on Whisper.
    func ingest(_ samples: [Float]) async {
        guard !samples.isEmpty else { return }

        let energy = rms(samples)
        ingestCount += 1
        if energy > maxRMSObserved { maxRMSObserved = energy }

        let isSpeech = classify(energy)
        adaptNoiseFloor(to: energy)

        if !firstChunkLogged {
            firstChunkLogged = true
            log.info("ingest first chunk: source=\(self.source.rawValue, privacy: .public) samples=\(samples.count) rms=\(energy)")
        }
        // Periodically dump RMS so we can confirm audio is actually flowing
        // and see where the gate currently sits.
        if ingestCount % 50 == 0 {
            log.info("ingest tick: source=\(self.source.rawValue, privacy: .public) count=\(self.ingestCount) maxRMS=\(self.maxRMSObserved) noiseFloor=\(self.noiseFloor) bufSec=\(Float(self.phraseBuffer.count) / Self.sampleRate)")
        }

        if isSpeech {
            // Tolerate a short blip inside a pause: only sustained
            // speech-level audio cancels the silence countdown, so a
            // single keystroke doesn't keep a finished phrase open.
            silenceBlipSamples += samples.count
            if silenceBlipSamples > Self.silenceBlipToleranceSamples {
                silenceRunSamples = 0
            }
            yieldSpeechActivity()
        } else {
            silenceBlipSamples = 0
            silenceRunSamples += samples.count
        }

        if phraseBuffer.isEmpty {
            guard isSpeech else {
                rememberPreRoll(samples)
                return
            }
            // Seed the phrase with the audio from just before the gate
            // opened so the first word keeps its onset.
            phraseBuffer = preRoll
            samplesSinceLastDecode = phraseBuffer.count
            preRoll.removeAll(keepingCapacity: true)
            silenceRunSamples = 0
            silenceBlipSamples = 0
        }

        if phraseStartedAt == nil {
            phraseStartedAt = Date()
        }
        phraseBuffer.append(contentsOf: samples)
        samplesSinceLastDecode += samples.count

        evaluateTriggers()
    }

    /// Decide whether the current buffer warrants a decode. Called after
    /// every ingest AND after every decode completes (a trigger that fired
    /// while a decode was in flight is re-detected here, not lost).
    private func evaluateTriggers() {
        guard !phraseBuffer.isEmpty, !decodeInFlight else { return }

        if silenceRunSamples >= Self.silenceFinalizeSamples {
            // Whisper on < ~0.7 s of audio is a hallucination machine. If
            // the speaker only produced a tiny blip before going silent,
            // drop the buffer instead of asking the model to invent text.
            if phraseBuffer.count < Self.minDecodeSamples {
                log.info("silence on tiny buffer: dropping, source=\(self.source.rawValue, privacy: .public) bufSec=\(Float(self.phraseBuffer.count) / Self.sampleRate)")
                discardPhrase()
                return
            }
            log.info("decode trigger: SILENCE finalize, source=\(self.source.rawValue, privacy: .public) bufSec=\(Float(self.phraseBuffer.count) / Self.sampleRate)")
            startDecode(finalize: true)
            return
        }

        if phraseBuffer.count >= self.maxPhraseSamples {
            log.info("decode trigger: MAX cap, source=\(self.source.rawValue, privacy: .public)")
            startDecode(finalize: true)
            return
        }

        if samplesSinceLastDecode >= self.effectiveStepSamples {
            log.info("decode trigger: STEP, source=\(self.source.rawValue, privacy: .public) bufSec=\(Float(self.phraseBuffer.count) / Self.sampleRate)")
            startDecode(finalize: false)
        }
    }

    /// Throw the current phrase away without decoding it.
    private func discardPhrase() {
        phraseBuffer.removeAll(keepingCapacity: false)
        samplesSinceLastDecode = 0
        silenceRunSamples = 0
        silenceBlipSamples = 0
        currentCaptionId = nil
        phraseStartedAt = nil
        phraseLanguage = nil
    }

    // MARK: - Decoding

    /// Kick off a decode in the background and return immediately. At most
    /// one decode runs per engine (one WhisperKit pipe can't be shared by
    /// concurrent `transcribe` calls).
    private func startDecode(finalize: Bool) {
        guard lease != nil, !decodeInFlight, !phraseBuffer.isEmpty else { return }
        decodeInFlight = true
        let gen = generation
        decodeTask = Task { [weak self] in
            await self?.decode(finalize: finalize, generation: gen)
        }
    }

    private func decode(finalize: Bool, generation gen: Int) async {
        defer {
            decodeInFlight = false
            // Audio kept arriving while we decoded; it may already satisfy
            // a trigger (e.g. the speaker went silent mid-decode).
            if gen == generation { evaluateTriggers() }
        }
        guard let lease, !phraseBuffer.isEmpty else { return }

        // Window this decode covers — the slice of `phraseBuffer` we're
        // responsible for and will consume on finalize.
        let windowCount = min(phraseBuffer.count, Self.maxSnapshotSamples)
        // Silence run at the moment this decode starts — the state the
        // decoded window ends in. Captured BEFORE the awaits below so a
        // pause that develops while we decode doesn't retroactively
        // validate a terminator that landed mid-sentence.
        let silenceRunAtDecodeStart = silenceRunSamples
        // What we actually hand the model is that window minus most of its
        // trailing silence (see `keepTrailingSilenceSamples`). The dropped
        // silence still counts as consumed — it carries no speech.
        var audio = Array(phraseBuffer.prefix(windowCount))
        let trailingSilence = min(silenceRunSamples, windowCount)
        if trailingSilence > Self.keepTrailingSilenceSamples {
            let drop = trailingSilence - Self.keepTrailingSilenceSamples
            if audio.count - drop >= Self.minDecodeSamples {
                audio.removeLast(drop)
            }
        }
        let startedAt = phraseStartedAt ?? Date()
        let id = currentCaptionId ?? UUID()
        if currentCaptionId == nil { currentCaptionId = id }
        samplesSinceLastDecode = 0

        // Language: a one-language pool locks the decoder; otherwise detect
        // once for the phrase and reuse that for the rest of its interim
        // decodes.
        let forced = await settings?.forcedWhisperLanguage
        let language = forced ?? phraseLanguage
        let options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: language,
            temperature: 0.0,
            // One fallback, not five. A window that trips a quality
            // threshold is re-decoded at a higher temperature; at interim
            // cadence five retries cost more wall-clock than the audio
            // they cover and we fall behind real time. The confidence gate
            // below catches whatever survives the single retry.
            temperatureFallbackCount: 1,
            usePrefillPrompt: true,
            usePrefillCache: true,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            promptTokens: promptTokens(forLanguage: language),
            compressionRatioThreshold: Self.maxCompressionRatio,
            logProbThreshold: Self.minAvgLogProb,
            noSpeechThreshold: Self.maxNoSpeechProb,
            chunkingStrategy: nil
        )

        log.info("decode start: source=\(self.source.rawValue, privacy: .public) audioSec=\(Float(audio.count) / Self.sampleRate) windowSec=\(Float(windowCount) / Self.sampleRate) finalize=\(finalize)")
        let decodeStarted = Date()

        let results: [TranscriptionResult]
        do {
            results = try await lease.transcribe(audio: audio, options: options)
        } catch {
            if !(error is CancellationError) {
                log.error("transcribe failed: \(error.localizedDescription)")
            }
            return
        }
        // `reset()` / `close()` ran while we were decoding: the buffer we
        // snapshotted no longer exists, so don't emit or consume anything.
        guard gen == generation, !Task.isCancelled else { return }

        let elapsed = Date().timeIntervalSince(decodeStarted)
        noteDecodeCost(elapsed)

        let text = TranscriptText.join(results.map(\.text))
        let detectedRaw = results.first?.language ?? ""
        let detected = Language(rawValue: detectedRaw)
        if forced == nil, phraseLanguage == nil, !detectedRaw.isEmpty {
            phraseLanguage = detectedRaw
        }

        log.info("decode result: source=\(self.source.rawValue, privacy: .public) lang=\(detectedRaw, privacy: .public) took=\(elapsed)s stepSec=\(Float(self.effectiveStepSamples) / Self.sampleRate) backlogSec=\(Float(self.phraseBuffer.count - windowCount) / Self.sampleRate) text=\"\(text, privacy: .public)\"")

        let accepted = await settings?.accepts(detected) ?? true
        guard gen == generation else { return }

        // Soft-finalize on a sentence terminator that the model already
        // produced. Skip if the caller already requested a hard finalize
        // (silence / max-cap) — avoids double work — and skip if the window
        // is too short for the punctuation to be a real end-of-thought.
        // The trailing-silence requirement keeps Whisper's habit of
        // dotting any truncated fragment from cutting a sentence (and a
        // word) in half.
        let endsSentence = !finalize
            && Self.endsWithSentenceTerminator(text)
            && windowCount >= Self.minPunctuationFinalizeSamples
            && silenceRunAtDecodeStart >= Self.minPunctuationFinalizeSilenceSamples
        let effectiveFinalize = finalize || endsSentence

        // Junk gates, cheapest first. A rejected decode still runs the
        // finalize bookkeeping below, otherwise the buffer would keep
        // accumulating the same bad audio.
        let rejection: String? = {
            if text.isEmpty { return "empty" }
            if !accepted { return "language \(detectedRaw) not in selected pool" }
            if !TranscriptText.hasContent(text) { return "no letters or digits" }
            if let reason = Self.lowConfidenceReason(results) { return reason }
            if Self.isTranscriptionWatermark(text) { return "known subtitle watermark" }
            return nil
        }()

        if let rejection {
            log.info("caption dropped (\(rejection, privacy: .public)): \"\(text, privacy: .public)\"")
        } else {
            let caption = Caption(
                id: id,
                source: source,
                text: text,
                language: detected,
                isFinal: effectiveFinalize,
                startedAt: startedAt,
                updatedAt: Date()
            )
            captionContinuation.yield(caption)
        }

        if effectiveFinalize {
            // Consume only the window we looked at; keep any samples that
            // arrived AFTER it as the head of the next phrase. Otherwise
            // the start of the next sentence (which the speaker may have
            // begun while we were decoding) gets dropped on the floor.
            let consumed = min(windowCount, phraseBuffer.count)
            phraseBuffer.removeFirst(consumed)
            // A tail shorter than ~0.3 s is just residual noise around the
            // sentence boundary; carrying it over only feeds Whisper more
            // hallucination fuel on the next decode. Same if the whole
            // tail is the silence the speaker is still in.
            if phraseBuffer.count < Self.minTailSamples || silenceRunSamples >= phraseBuffer.count {
                phraseBuffer.removeAll(keepingCapacity: false)
            }
            // The tail (audio that arrived while decoding) has never been
            // decoded — count it toward the next STEP trigger.
            samplesSinceLastDecode = phraseBuffer.count
            currentCaptionId = nil
            phraseStartedAt = phraseBuffer.isEmpty ? nil : Date()
            phraseLanguage = phraseBuffer.isEmpty ? nil : phraseLanguage
            let reason = finalize ? "external" : "punctuation"
            log.info("finalize: source=\(self.source.rawValue, privacy: .public) reason=\(reason, privacy: .public) consumed=\(consumed) tailSec=\(Float(self.phraseBuffer.count) / Self.sampleRate)")
        }
    }

    /// Keep the interim re-decode cadence slower than the model actually
    /// is on this machine. Re-decoding faster than `transcribe()` returns
    /// queues work faster than it drains, and every bubble then lands
    /// later than the one before it for the rest of the meeting.
    private func noteDecodeCost(_ elapsed: TimeInterval) {
        decodeCostEMA = decodeCostEMA == 0 ? elapsed : decodeCostEMA * 0.7 + elapsed * 0.3
        let needed = Int(Float(decodeCostEMA * 1.2) * Self.sampleRate)
        effectiveStepSamples = min(max(decodeStepSamples, needed), maxPhraseSamples)
    }

    // MARK: - Quality gates

    /// Mirrors WhisperKit's own fallback thresholds. WhisperKit uses them
    /// to decide whether to RETRY a window at a higher temperature — but a
    /// window that fails every retry is still handed back to us, and that
    /// text is exactly the hallucination we must not show.
    private static let maxNoSpeechProb: Float = 0.6
    private static let minAvgLogProb: Float = -1.0
    private static let maxCompressionRatio: Float = 2.4

    /// Non-nil when the returned segments look like invented text.
    private nonisolated static func lowConfidenceReason(_ results: [TranscriptionResult]) -> String? {
        let segments = results.flatMap { $0.segments }
        guard !segments.isEmpty else { return nil }

        // Repetition loop ("okay okay okay okay…"): one bad segment is
        // enough, the text is unusable either way.
        if let repeated = segments.first(where: { $0.compressionRatio > maxCompressionRatio }) {
            return "compressionRatio=\(repeated.compressionRatio)"
        }
        // Silence filled in by the model: high no-speech probability AND
        // low token confidence (Whisper's own joint criterion). Require
        // EVERY segment to look that way so one weak segment can't kill an
        // otherwise good sentence.
        let allSilent = segments.allSatisfy {
            $0.noSpeechProb > maxNoSpeechProb && $0.avgLogprob < minAvgLogProb
        }
        if allSilent {
            let worst = segments.max(by: { $0.noSpeechProb < $1.noSpeechProb })
            return "noSpeechProb=\(worst?.noSpeechProb ?? 0) avgLogprob=\(worst?.avgLogprob ?? 0)"
        }
        return nil
    }

    /// Boilerplate Whisper reproduces from its training data (YouTube
    /// subtitle credits, channel sign-offs) when handed near-silence.
    /// Normalised to lowercase with whitespace removed, matched as a
    /// substring. Short politeness ("thank you", "谢谢") is deliberately
    /// NOT listed — it's said in real meetings constantly, and the
    /// confidence gate above already covers the silent-window case.
    private static let transcriptionWatermarks: [String] = [
        "amara.org",
        "subtitlesby",
        "subtitledby",
        "transcriptionby",
        "thanksforwatching",
        "thankyouforwatching",
        "pleasesubscribe",
        "likeandsubscribe",
        "字幕由",
        "字幕组",
        "字幕組",
        "请不吝点赞",
        "点赞订阅",
        "ご視聴ありがとうございました",
    ]
    /// Only treat a watermark match as junk while it IS basically the
    /// whole caption. A long genuine sentence that happens to contain
    /// "thanks for watching" stays.
    private static let maxWatermarkChars = 48

    private nonisolated static func isTranscriptionWatermark(_ text: String) -> Bool {
        let needle = text.lowercased().filter { !$0.isWhitespace }
        guard needle.count <= maxWatermarkChars else { return false }
        return transcriptionWatermarks.contains { needle.contains($0) }
    }

    /// Whisper places `.` / `?` / `!` / `…` (and `。？！` for CJK) reliably
    /// even on fast speech. We detect a sentence end so the streaming UI
    /// can flush the bubble without waiting for an audible pause.
    private nonisolated static func endsWithSentenceTerminator(_ text: String) -> Bool {
        TranscriptText.endsWithSentenceTerminator(text)
    }

    private nonisolated func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        return vDSP.rootMeanSquare(samples)
    }
}

// MARK: - Shared WhisperKit pool

/// Borrower's handle into a `WhisperKitPool` entry. Every method hops to
/// the pool actor; `transcribe` is additionally serialized pool-wide (see
/// the pool's documentation).
final nonisolated class WhisperKitLease: Sendable {
    private let pool: WhisperKitPool
    private let leaseID: UUID

    fileprivate init(pool: WhisperKitPool, leaseID: UUID) {
        self.pool = pool
        self.leaseID = leaseID
    }

    func transcribe(audio: [Float], options: DecodingOptions) async throws -> [TranscriptionResult] {
        try await pool.transcribe(leaseID: leaseID, audio: audio, options: options)
    }

    /// Tokenize `text` with the shared pipeline's tokenizer; nil when the
    /// tokenizer is unavailable or the lease is stale.
    func encodePrompt(text: String) async -> [Int]? {
        await pool.encodePrompt(leaseID: leaseID, text: text)
    }

    func release() async {
        await pool.release(leaseID: leaseID)
    }
}

/// Owns the actual WhisperKit pipelines and lends them to `WhisperEngine`
/// instances.
///
/// Why a pool: `CaptionStream` runs one engine per audio source (mic +
/// system audio), and each engine used to load its OWN copy of the model —
/// ~500 MB (`small`) to ~1.5 GB (`medium`) resident, twice over. A second
/// copy buys no real parallelism either: WhisperKit isn't safe for
/// concurrent `transcribe` calls on one instance, and on Apple Silicon the
/// ANE serializes the encoder work anyway, so the "parallel" decodes
/// mostly just contended for the same compute. The pool loads ONE pipeline
/// per distinct config and serializes decodes through it:
///
///   * memory halves for the dual-source case;
///   * per-engine interim cadence is bounded by the shared decode queue —
///     with `medium` and both sources speaking continuously, updates can
///     be slower than the old contended-parallel setup. Each engine's
///     decode-cost EMA absorbs this: `noteDecodeCost` measures wall-clock
///     INCLUDING queue wait, so the step cadence self-regulates.
///
/// Leases are reference-counted; the entry (and its memory) is dropped
/// when the last borrower releases. A second acquire for the same config
/// while a load is in flight awaits the same load task instead of
/// racing its own.
actor WhisperKitPool {

    private struct Key: Hashable {
        let model: String
        let modelFolder: String
        let tokenizerFolder: String?
    }

    private final class Entry {
        var pipe: WhisperKit?
        var loadTask: Task<WhisperKit, Error>?
        var refCount = 0
    }

    private let log = Log.WhisperEngine

    private var entries: [Key: Entry] = [:]
    /// leaseID → key, so `release(_:)` doesn't need the config again.
    private var leaseKeys: [UUID: Key] = [:]

    /// Decode serialization. Actor reentrancy lets a second `transcribe`
    /// enter while the first is suspended inside WhisperKit — and
    /// concurrent `transcribe` calls on one WhisperKit are exactly what
    /// we must never allow. FIFO handoff: a released slot is passed
    /// straight to the first waiter.
    private var decodeBusy = false
    private var decodeWaiters: [CheckedContinuation<Void, Never>] = []

    private func awaitDecodeSlot() async {
        if !decodeBusy {
            decodeBusy = true
            return
        }
        await withCheckedContinuation { cont in
            decodeWaiters.append(cont)
        }
    }

    private func releaseDecodeSlot() {
        if let next = decodeWaiters.first {
            decodeWaiters.removeFirst()
            // Ownership transfers with the resume; decodeBusy stays true.
            next.resume()
        } else {
            decodeBusy = false
        }
    }

    // MARK: - Leasing

    func acquire(model: String, modelFolder: String, tokenizerFolder: String?) async throws -> WhisperKitLease {
        let key = Key(model: model, modelFolder: modelFolder, tokenizerFolder: tokenizerFolder)
        let entry: Entry
        if let existing = entries[key] {
            entry = existing
        } else {
            entry = Entry()
            entries[key] = entry
        }
        entry.refCount += 1
        let leaseID = UUID()
        leaseKeys[leaseID] = key

        do {
            _ = try await loadedPipe(entry: entry, key: key)
            return WhisperKitLease(pool: self, leaseID: leaseID)
        } catch {
            release(leaseID: leaseID)
            throw error
        }
    }

    /// Load (or join the in-flight load of) the pipeline for `key`.
    private func loadedPipe(entry: Entry, key: Key) async throws -> WhisperKit {
        if let pipe = entry.pipe { return pipe }
        if let loadTask = entry.loadTask { return try await loadTask.value }

        let config = WhisperKitConfig(
            model: key.model,
            modelFolder: key.modelFolder,
            tokenizerFolder: key.tokenizerFolder.map { URL(fileURLWithPath: $0) },
            download: false
        )
        let task = Task { try await WhisperKit(config) }
        entry.loadTask = task
        do {
            let pipe = try await task.value
            entry.pipe = pipe
            entry.loadTask = nil
            log.info("whisper pool loaded \(key.model, privacy: .public) (leases=\(entry.refCount))")
            return pipe
        } catch {
            entry.loadTask = nil
            throw error
        }
    }

    // MARK: - Borrower operations

    fileprivate func transcribe(leaseID: UUID, audio: [Float], options: DecodingOptions) async throws -> [TranscriptionResult] {
        guard let key = leaseKeys[leaseID], let pipe = entries[key]?.pipe else {
            throw WhisperEngineError.notReady
        }
        await awaitDecodeSlot()
        defer { releaseDecodeSlot() }
        return try await pipe.transcribe(audioArray: audio, decodeOptions: options)
    }

    fileprivate func encodePrompt(leaseID: UUID, text: String) -> [Int]? {
        guard let key = leaseKeys[leaseID], let pipe = entries[key]?.pipe else { return nil }
        return pipe.tokenizer?.encode(text: text)
    }

    func release(leaseID: UUID) {
        guard let key = leaseKeys.removeValue(forKey: leaseID) else { return }
        guard let entry = entries[key] else { return }
        entry.refCount -= 1
        if entry.refCount <= 0, entry.loadTask == nil {
            // Last borrower gone — drop the entry (ARC frees the model
            // weights) so the process doesn't hold them forever.
            entries.removeValue(forKey: key)
            log.info("whisper pool released \(key.model, privacy: .public) (last lease)")
        }
    }
}
