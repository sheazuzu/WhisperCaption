import Foundation
import OSLog

/// Cloud transcription via Soniox stt-rt-v6 over WebSocket. One
/// engine instance = one logical stream that survives any number of
/// socket disconnects: socket dies → open new socket, re-send config,
/// replay un-finalised audio, keep going. Consumer sees a single
/// uninterrupted `captions` AsyncStream.
///
/// Why Soniox:
///   - Universal real multilingual (60+ languages) with native
///     code-switching — the detection runs per-token, so "I like 这个
///     model" transcribes with each span tagged correctly. Deepgram
///     Nova-3 has a hard-coded multilingual whitelist; Soniox doesn't.
///   - $0.17/h, cheaper than ElevenLabs ($0.40/h), close to Deepgram
///     Nova-3 ($0.26/h).
///   - ~250 ms end-to-end latency on their reported benchmarks.
///
/// Auth flow (unlike Deepgram / ElevenLabs / AssemblyAI, Soniox does
/// NOT use HTTP headers or subprotocols):
///   1. Open WS to `wss://stt-rt.soniox.com/transcribe-websocket`.
///   2. First frame = JSON config carrying `api_key` + model params.
///   3. Subsequent frames = raw binary PCM (16 kHz mono Int16 LE).
///
/// Wire format:
///   - Send: config JSON once, then binary PCM chunks.
///   - Recv: JSON `{"tokens":[{"text":..,"is_final":..,"language":..}]}`
///     per message. End-of-utterance arrives as a special `<end>` token
///     with is_final=true (enabled via `enable_endpoint_detection`).
///
/// How we emit captions:
///   - Keep a buffer of "finalized token text" (locked in by the server)
///     and a trailing "live token text" (still revising). Each incoming
///     message updates both, we emit the concatenation as an interim
///     caption keyed by the current utterance's UUID.
///   - On `<end>` token: finalize the current utterance (emit one
///     last Caption with isFinal=true), drop pending audio buffer so
///     a reconnect doesn't replay already-finalized words, start a
///     fresh utterance id.
///
/// Reconnect strategy: tail audio buffer, exponential backoff with jitter,
/// application keepalive plus heartbeat PING, and generation isolation.
/// Recoverable server errors retry without ending the caption stream;
/// authentication, billing and invalid configuration still surface as failures.
actor SonioxEngine: TranscriptionEngine {

    /// stt-rt-v6 supports 60+ languages with per-token detection.
    /// We expose the full set we have `Language` cases for; anything
    /// outside falls through to the engine's auto-detect.
    static let supportedLanguages: [Language] = Language.allCases

    private let log = Log.SonioxEngine

    private let source: CaptionSource
    private let apiKey: String
    private let vocabularyHint: String
    /// Request `enable_speaker_diarization` in the session config so
    /// tokens carry a `speaker` field. Off by default.
    private let diarize: Bool
    private weak var settings: LanguageSettings?

    nonisolated let captions: AsyncStream<Caption>
    nonisolated let events: AsyncStream<EngineEvent>
    private let captionContinuation: AsyncStream<Caption>.Continuation
    private let eventContinuation: AsyncStream<EngineEvent>.Continuation

    private let webSocketFactory: WebSocketFactory
    private var task: WebSocketTransport?
    private var receiveLoop: Task<Void, Never>?
    private var heartbeatLoop: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    private let heartbeatInterval: TimeInterval
    private let heartbeatPongTimeout: TimeInterval

    private var loadState: WhisperLoadState = .idle

    /// Running utterance state. `finalizedPrefix` accumulates tokens the
    /// server has already locked in (is_final=true, not <end>). The
    /// current emit is `finalizedPrefix + livePartial`. Both reset
    /// to empty on <end> and on close.
    private var currentCaptionId: UUID?
    private var phraseStartedAt: Date?
    private var finalizedPrefix: String = ""
    private var livePartial: String = ""

    /// Diarization speaker of the utterance currently being emitted
    /// (0-based, from token `speaker` fields). nil while diarization is
    /// off or until the first labelled token of an utterance arrives.
    /// A change mid-stream is treated as a turn boundary: the running
    /// utterance commits as final and the next caption opens under the
    /// new speaker.
    private var currentSpeaker: Int?

    /// Snapshot of the last non-empty `composedText` we actually emitted
    /// in this utterance. Needed because Soniox will sometimes send the
    /// `<end>` marker in a frame that no longer contains the preceding
    /// final tokens (they're already committed server-side), which
    /// would leave us with empty buffers at commit time and no final
    /// caption to emit — the UI then times the pending interim bubble
    /// out and the sentence appears to vanish a few seconds after it
    /// was spoken. Keeping the last text lets us commit it on <end>.
    private var lastEmittedText: String = ""

    /// Most recent language code the server reported on any token in
    /// the current utterance. We can't trust the first token because
    /// code-switching revises later — but using the most recent is a
    /// good enough approximation for the UI/translator.
    private var currentUtteranceLanguage: Language?

    private enum ConnState {
        case idle
        case connecting
        case connected
        case reconnecting
        case closed
    }
    private var connState: ConnState = .idle
    private var generation: Int = 0

    /// Rolling buffer of un-finalised Int16-LE PCM. Cleared on every
    /// `<end>` token. Capped at 60s (~1.9 MB) FIFO.
    private var pendingAudio = Data()
    private static let pendingAudioCapBytes = 60 * 16_000 * 2

    private var lastSendErrorLogAt: Date?

    private var connectedAt: Date?
    private var reconnectAttempt = 0
    private var replayOffset = 0

    init(
        source: CaptionSource,
        apiKey: String,
        vocabularyHint: String = "",
        diarize: Bool = false,
        settings: LanguageSettings,
        webSocketFactory: WebSocketFactory? = nil,
        heartbeatInterval: TimeInterval = 5,
        heartbeatPongTimeout: TimeInterval = 10
    ) {
        self.source = source
        self.apiKey = apiKey
        self.vocabularyHint = vocabularyHint
        self.diarize = diarize
        self.settings = settings
        self.heartbeatInterval = heartbeatInterval
        self.heartbeatPongTimeout = heartbeatPongTimeout

        if let webSocketFactory {
            self.webSocketFactory = webSocketFactory
        } else {
            let config = URLSessionConfiguration.default
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest = 30
            let session = URLSession(configuration: config)
            self.webSocketFactory = URLSessionWebSocketFactory(session: session)
        }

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

    func loadStateSnapshot() -> WhisperLoadState { loadState }

    // MARK: - Lifecycle

    func prepare() async {
        guard connState == .idle else { return }
        guard !apiKey.isEmpty else {
            loadState = .failed("Soniox API key is not set. Open Settings → Speech Recognition and paste your key from console.soniox.com → API Keys.")
            connState = .closed
            return
        }

        loadState = .loading(progress: 0, message: "Connecting to Soniox…")

        let outcome = await connectOnce()
        guard connState != .closed else { return }
        guard !Task.isCancelled else { close(); return }
        switch outcome {
        case .success:
            loadState = .ready
            activateConnection()
        case .fatal(let message):
            loadState = .failed(message)
            close()
        case .transient(let message):
            log.error("soniox initial connect transient: \(message, privacy: .private); reconnecting…")
            loadState = .ready
            connState = .reconnecting
            startReconnectLoop()
        }
    }

    func reset() {
        currentCaptionId = nil
        phraseStartedAt = nil
        finalizedPrefix = ""
        livePartial = ""
        lastEmittedText = ""
        currentUtteranceLanguage = nil
        currentSpeaker = nil
        pendingAudio.removeAll(keepingCapacity: true)
        replayOffset = 0
    }

    func close() {
        connState = .closed
        generation &+= 1
        receiveLoop?.cancel()
        receiveLoop = nil
        heartbeatLoop?.cancel()
        heartbeatLoop = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        if let task {
            // Soniox: send empty string = graceful end-of-stream.
            Task {
                try? await task.send("")
                task.cancel(closeCode: .normalClosure, reason: nil)
            }
        }
        task = nil
        pendingAudio.removeAll(keepingCapacity: false)
        finalizedPrefix = ""
        livePartial = ""
        lastEmittedText = ""
        currentUtteranceLanguage = nil
        connectedAt = nil
        reconnectAttempt = 0
        replayOffset = 0
        captionContinuation.finish()
        eventContinuation.finish()
    }

    // MARK: - Connect

    private enum ConnectOutcome {
        case success
        case fatal(String)
        case transient(String)
    }

    private func connectOnce() async -> ConnectOutcome {
        guard connState != .closed, !Task.isCancelled else { return .transient("Connection cancelled") }
        guard let url = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket") else {
            return .fatal("Internal: failed to build Soniox URL")
        }
        connState = .connecting
        generation &+= 1
        let myGen = generation
        let settingsRef = self.settings
        let selected: Set<Language> = await MainActor.run {
            settingsRef?.selectedLanguages ?? [.en]
        }
        guard myGen == generation, connState != .closed, !Task.isCancelled else {
            return .transient("Connection cancelled")
        }

        // Subprotocol-based auth: Soniox accepts the key via
        // `Authorization: Bearer <key>` (stripped by URLSessionWebSocketTask)
        // or via the WebSocket protocols list — exactly `soniox-api-key`
        // plus the key. The `api_key` field in the start request is
        // deprecated (connections relying on it alone are refused from
        // 15 Jan 2027); we keep sending it too during the transition,
        // which is allowed as long as it matches the connection key.
        let newTask = webSocketFactory.open(url: url, protocols: ["soniox-api-key", apiKey])
        self.task = newTask
        let watchdog = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(30))
            } catch { return }
            await self?.connectionTimedOut(generation: myGen)
        }
        defer { watchdog.cancel() }
        let configJSON = Self.buildConfigJSON(
            apiKey: apiKey,
            selectedLanguages: selected,
            vocabularyHint: vocabularyHint,
            diarize: diarize
        )
        do {
            try await newTask.send(configJSON)
            try Task.checkCancellation()
            guard myGen == generation, connState != .closed else { throw CancellationError() }
            finalizedPrefix = ""
            livePartial = ""
            try await flushPendingAudio(generation: myGen)
            try Task.checkCancellation()
            guard myGen == generation, connState != .closed else { throw CancellationError() }
        } catch {
            newTask.cancel(closeCode: .abnormalClosure, reason: nil)
            if myGen == generation { self.task = nil }
            return .transient("failed to initialize Soniox connection: \(error.localizedDescription)")
        }

        let langsLabel = selected.map(\.rawValue).sorted().joined(separator: "+")
        log.info("soniox websocket opened: source=\(self.source.rawValue, privacy: .public) langs=\(langsLabel, privacy: .public) diarize=\(self.diarize) gen=\(myGen)")
        return .success
    }

    private func connectionTimedOut(generation g: Int) {
        guard g == generation, connState == .connecting else { return }
        generation &+= 1
        task?.cancel(closeCode: .abnormalClosure, reason: nil)
        task = nil
    }

    private func activateConnection() {
        connState = .connected
        connectedAt = Date()
        let myGen = generation
        receiveLoop = Task { [weak self] in
            await self?.runReceiveLoop(generation: myGen)
        }
        startHeartbeat()
    }

    /// Build the Soniox session config as a JSON string. Called once
    /// per (re)connect right after the socket handshake. Soniox's
    /// server expects every top-level field named exactly as below;
    /// unknown fields are rejected with an error frame.
    private nonisolated static func buildConfigJSON(
        apiKey: String,
        selectedLanguages: Set<Language>,
        vocabularyHint: String,
        diarize: Bool
    ) -> String {
        // Build language_hints only when the user restricted to a
        // subset. Omitting the field entirely means "detect anything".
        let hints: [String]? = {
            if selectedLanguages.isEmpty { return nil }
            // Soniox uses ISO 639-1 (two-letter) codes. Our Language
            // rawValue is already that for the common ones.
            let codes = selectedLanguages.map(\.rawValue).sorted()
            return codes
        }()

        // Vocabulary hint → Soniox "context" field, comma-separated.
        let context = Self.parseKeyterms(from: vocabularyHint, limit: 100)
            .joined(separator: ", ")

        var config: [String: Any] = [
            "api_key": apiKey,
            "model": "stt-rt-v6",
            "audio_format": "pcm_s16le",
            "sample_rate": 16_000,
            "num_channels": 1,
            // Per-token language detection — Soniox's defining feature.
            // Without this, every token comes back with the same
            // language field and code-switching loses granularity.
            "enable_language_identification": true,
            // Server inserts a `<end>` token when it detects an
            // utterance boundary, which is how we know when to flip
            // isFinal and clear pendingAudio.
            "enable_endpoint_detection": true,
        ]
        if diarize {
            // Token-level speaker labels — each token in the result
            // frames gains a `speaker` field ("0", "1", …). Speaker
            // turns become caption boundaries downstream.
            config["enable_speaker_diarization"] = true
        }
        if let hints, !hints.isEmpty {
            config["language_hints"] = hints
        }
        if !context.isEmpty {
            config["context"] = context
        }

        // JSONSerialization gives us the shape the server expects.
        // `.sortedKeys` makes the wire format deterministic — dictionary
        // hash ordering otherwise varies between calls, which broke the
        // "same config on every (re)connect" test on string equality
        // (and makes log diffs unreadable).
        if let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        // Fallback — minimum viable config so handshake doesn't
        // deadlock if something exotic goes wrong with serialization.
        return "{\"api_key\":\"\(apiKey)\",\"model\":\"stt-rt-v6\",\"audio_format\":\"pcm_s16le\",\"sample_rate\":16000,\"num_channels\":1}"
    }

    // MARK: - Reconnect

    private func startReconnectLoop() {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            await self?.runReconnectLoop()
        }
    }

    private func runReconnectLoop() async {
        while !Task.isCancelled {
            guard connState == .reconnecting else { return }
            let delay = Self.backoffDelay(attempt: reconnectAttempt)
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            guard connState == .reconnecting, !Task.isCancelled else { return }
            reconnectAttempt = min(reconnectAttempt + 1, 4)
            let outcome = await connectOnce()
            guard connState != .closed else { return }
            guard !Task.isCancelled else { close(); return }
            switch outcome {
            case .success:
                activateConnection()
                log.info("soniox reconnected (delay≈\(String(format: "%.1f", delay))s)")
                // New server-side session → diarization numbering
                // restarts. Let the coordinator reset the speaker
                // namespace and mark the boundary in the timeline.
                eventContinuation.yield(.streamResumed)
                return
            case .fatal(let msg):
                loadState = .failed(msg)
                close()
                return
            case .transient(let msg):
                connState = .reconnecting
                log.error("soniox reconnect failed: \(msg, privacy: .private)")
            }
        }
    }

    private nonisolated static func backoffDelay(attempt: Int) -> Double {
        let base = min(8.0, 0.5 * pow(2.0, Double(attempt)))
        let jitter = Double.random(in: 0.8...1.2)
        return base * jitter
    }

    private func triggerReconnect(reason: String) {
        guard connState == .connected else { return }
        log.error("soniox disconnected: \(reason, privacy: .private); reconnecting…")
        if let openedAt = connectedAt, Date().timeIntervalSince(openedAt) >= 60 {
            reconnectAttempt = 0
        }
        connectedAt = nil
        connState = .reconnecting
        generation &+= 1
        receiveLoop?.cancel()
        receiveLoop = nil
        heartbeatLoop?.cancel()
        heartbeatLoop = nil
        if let t = task {
            t.cancel(closeCode: .abnormalClosure, reason: nil)
        }
        task = nil
        startReconnectLoop()
    }

    // MARK: - Ingest

    func ingest(_ samples: [Float]) async {
        guard !samples.isEmpty else { return }
        guard connState != .closed && connState != .idle else { return }

        let pcm = Self.float32ToInt16LE(samples)

        pendingAudio.append(pcm)
        if pendingAudio.count > Self.pendingAudioCapBytes {
            // Batch-trim (one half-cap cut) instead of a per-chunk slide:
            // at the cap the old removeFirst(excess ≈ 320 B) copied the
            // remaining ~1.9 MB on EVERY ingest — up to ~100 chunks/s
            // whenever the server stops finalizing (pure silence sends
            // no <end> at all). Amortized O(1) per byte; the buffer
            // stays within 30–60 s.
            let excess = pendingAudio.count - Self.pendingAudioCapBytes / 2
            pendingAudio.removeFirst(excess)
            replayOffset = max(0, replayOffset - excess)
        }

        guard connState == .connected, let task else { return }
        let myGen = generation
        do {
            try await task.send(pcm)
        } catch {
            guard myGen == generation, !Task.isCancelled else { return }
            let now = Date()
            if lastSendErrorLogAt.map({ now.timeIntervalSince($0) >= 1.0 }) ?? true {
                log.error("soniox send failed: \(error.localizedDescription, privacy: .public)")
                lastSendErrorLogAt = now
            }
            triggerReconnect(reason: "send failed: \(error.localizedDescription)")
        }
    }

    private func flushPendingAudio(generation g: Int) async throws {
        replayOffset = 0
        while replayOffset < pendingAudio.count {
            try Task.checkCancellation()
            guard g == generation, connState != .closed, let task else { throw CancellationError() }
            let audio = Data(pendingAudio.dropFirst(replayOffset))
            replayOffset = pendingAudio.count
            try await task.send(audio)
            guard g == generation, connState != .closed else { throw CancellationError() }
            log.info("soniox replayed \(audio.count) bytes of pending audio after reconnect")
        }
    }

    // MARK: - Receive

    private func runReceiveLoop(generation g: Int) async {
        while !Task.isCancelled {
            guard let t = self.taskIfCurrent(generation: g) else { return }
            do {
                let message = try await t.receive()
                await self.handle(message: message, generation: g)
            } catch {
                self.onReceiveError(error, generation: g)
                return
            }
        }
    }

    private func taskIfCurrent(generation g: Int) -> WebSocketTransport? {
        guard g == generation else { return nil }
        return task
    }

    private func onReceiveError(_ error: Error, generation g: Int) {
        guard g == generation else { return }
        triggerReconnect(reason: "recv failed: \(error.localizedDescription)")
    }

    private func handle(message: WebSocketTransportMessage, generation g: Int) async {
        guard g == generation else { return }
        switch message {
        case .string(let text):
            await parseAndEmit(json: text, generation: g)
        case .data(let data):
            if let s = String(data: data, encoding: .utf8) {
                await parseAndEmit(json: s, generation: g)
            }
        }
    }

    // MARK: - JSON → Caption

    private struct SonioxMessage: Decodable {
        let tokens: [SonioxToken]?
        let error_code: Int?
        let error_type: String?
        let error_message: String?
        /// Server-sent "finished" marker: Soniox sometimes sends an
        /// empty JSON `{"finished":true}` as graceful close. We don't
        /// need it for emission but we don't want to crash parsing.
        let finished: Bool?
    }

    private struct SonioxToken: Decodable {
        let text: String?
        let is_final: Bool?
        let language: String?
        /// Speaker label — present only when the session was configured
        /// with `enable_speaker_diarization`. The docs specify 1-based
        /// strings ("1", "2", …); the decoder also tolerates a raw JSON
        /// number so a server-side type change can't drop whole frames.
        let speaker: String?

        private enum CodingKeys: String, CodingKey {
            case text, is_final, language, speaker
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            text = try c.decodeIfPresent(String.self, forKey: .text)
            is_final = try c.decodeIfPresent(Bool.self, forKey: .is_final)
            language = try c.decodeIfPresent(String.self, forKey: .language)
            if let s = try? c.decodeIfPresent(String.self, forKey: .speaker) {
                speaker = s
            } else if let i = try? c.decodeIfPresent(Int.self, forKey: .speaker) {
                speaker = String(i)
            } else {
                speaker = nil
            }
        }
    }

    /// Soniox's special end-of-utterance token. When this appears with
    /// `is_final=true`, we commit whatever we've accumulated as the
    /// final caption and reset for the next utterance.
    private static let endOfUtteranceMarker = "<end>"

    private nonisolated static func isRecoverableServerError(code: Int, type: String?) -> Bool {
        if let type {
            return ["request_timeout", "max_duration_reached", "limit_exceeded",
                    "max_concurrent_connections_reached", "internal_error", "service_unavailable"].contains(type)
        }
        return [408, 413, 429, 500, 503].contains(code)
    }

    private func parseAndEmit(json: String, generation g: Int) async {
        // Dump raw frame for post-mortem of Soniox protocol quirks.
        // debug-level: off by default in Release, visible via
        //   log stream --predicate 'subsystem=="com.sheazuzu.MeetAndNote" AND category=="SonioxEngine"' --level debug
        log.debug("soniox raw frame: \(json, privacy: .private)")

        guard let data = json.data(using: .utf8) else { return }
        let decoded: SonioxMessage
        do {
            decoded = try JSONDecoder().decode(SonioxMessage.self, from: data)
        } catch {
            log.error("soniox json decode failed: \(error.localizedDescription, privacy: .public) raw=\(json, privacy: .private)")
            return
        }

        if let code = decoded.error_code {
            let msg = decoded.error_message ?? "unknown error"
            if Self.isRecoverableServerError(code: code, type: decoded.error_type) {
                triggerReconnect(reason: "Soniox server error \(code): \(msg)")
            } else {
                log.error("soniox server error \(code): \(msg, privacy: .private)")
                loadState = .failed("Soniox server error \(code): \(msg)")
                close()
            }
            return
        }

        guard let tokens = decoded.tokens, !tokens.isEmpty else { return }

        // Soniox token semantics (empirically verified from real
        // traffic — the previous two implementations got this
        // wrong in opposite directions):
        //
        //   • `is_final=true`  tokens are INCREMENTAL. The server
        //     emits each committed token EXACTLY ONCE and never
        //     repeats it in later frames. We APPEND these to
        //     `finalizedPrefix`.
        //   • `is_final=false` tokens are a SNAPSHOT of the current
        //     live tail. Each frame re-sends the entire still-
        //     tentative suffix. We REPLACE `livePartial` with the
        //     fresh snapshot each frame.
        //   • The special `<end>` token (is_final=true, text="<end>")
        //     is the endpoint-detection boundary. It means
        //     `finalizedPrefix` as it stands right now is the final
        //     utterance text — commit it, then clear everything for
        //     the next utterance.
        //
        // Why "live is a snapshot" and not increment: the server
        // keeps revising the tentative tail as more audio arrives
        // (classic streaming beam-search behaviour). If we accumulated
        // live tokens, every revision would compound into the UI.
        //
        // Why "final is increment" and not snapshot: once a token is
        // committed, the server drops it from later snapshots to save
        // bytes. If we rebuilt the buffer from each frame, finalised
        // text older than the current frame's window would vanish —
        // which was exactly the "sentence disappears" symptom.
        var incomingFinalDelta = ""
        var newLiveSnapshot = ""
        var sawEndMarker = false
        var frameLanguage: Language? = nil
        /// Speaker of the most recent labelled token in this frame —
        /// tokens arrive chronologically, so the last one is what the
        /// live tail is being attributed to right now.
        var frameSpeaker: Int? = nil

        for tok in tokens {
            guard let text = tok.text, !text.isEmpty else { continue }

            // End-of-utterance marker — committed, but it's not part
            // of the transcript itself. Record and skip.
            if text == Self.endOfUtteranceMarker, tok.is_final == true {
                sawEndMarker = true
                continue
            }

            if let langCode = tok.language,
               let lang = Self.language(fromCode: langCode) {
                frameLanguage = lang
            }
            if let raw = tok.speaker, let n = Int(raw) {
                // Soniox labels speakers from "1" (1-based strings, per
                // the official docs examples); normalize to the 0-based
                // convention shared with Deepgram/ElevenLabs so badges,
                // colors and exports line up across engines.
                frameSpeaker = max(0, n - 1)
            }

            if tok.is_final == true {
                incomingFinalDelta += text
            } else {
                newLiveSnapshot += text
            }
        }

        // --- Speaker turn change (diarization) ---
        // The trailing token now belongs to someone else: commit what
        // the old speaker said as a final caption, reset the utterance
        // accumulator, and let this frame's tokens start a fresh
        // utterance under the new speaker. This runs BEFORE the update
        // rules apply — the incoming delta belongs to the new speaker.
        // Guarded on `currentCaptionId != nil` so utterances the
        // language filter never displayed aren't resurrected here.
        if let newSpeaker = frameSpeaker, let oldSpeaker = currentSpeaker,
           newSpeaker != oldSpeaker, let commitId = currentCaptionId {
            let commitText = (finalizedPrefix + livePartial)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !commitText.isEmpty {
                captionContinuation.yield(Caption(
                    id: commitId,
                    source: source,
                    text: commitText,
                    language: currentUtteranceLanguage,
                    isFinal: true,
                    startedAt: phraseStartedAt ?? Date(),
                    updatedAt: Date(),
                    speaker: oldSpeaker
                ))
                log.debug("soniox speaker turn: commit \"\(commitText, privacy: .private)\" speaker=\(oldSpeaker) → \(newSpeaker)")
            }
            resetUtteranceAccumulator()
        }
        if let newSpeaker = frameSpeaker {
            currentSpeaker = newSpeaker
        }

        // Apply the two different update rules:
        finalizedPrefix += incomingFinalDelta    // increment-append
        livePartial = newLiveSnapshot            // snapshot-replace

        log.debug("soniox state: finalDelta=\"\(incomingFinalDelta, privacy: .private)\" liveSnap=\"\(newLiveSnapshot, privacy: .private)\" end=\(sawEndMarker) → finalizedPrefix=\"\(self.finalizedPrefix, privacy: .private)\" livePartial=\"\(self.livePartial, privacy: .private)\"")

        if let frameLanguage {
            currentUtteranceLanguage = frameLanguage
        }

        let composedText = (finalizedPrefix + livePartial)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // On <end>, the final caption text is `finalizedPrefix` by
        // itself — any still-live tokens were discarded by the server
        // when it decided the utterance ended. Switch the composed
        // text to that cleaner final form so the committed bubble
        // doesn't carry stale partial-decoder guesses.
        let finalCommitText: String = {
            if sawEndMarker {
                let committed = finalizedPrefix
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !committed.isEmpty { return committed }
                // No committed text at all this utterance — fall back
                // to whatever we last showed (handles edge case where
                // Soniox commits via <end> without emitting a prior
                // is_final=true token for the content).
                return lastEmittedText
            }
            return composedText
        }()

        let textToEmit = sawEndMarker ? finalCommitText : composedText

        if textToEmit.isEmpty {
            // No content to show. On <end> still reset state so the
            // next utterance starts clean.
            if sawEndMarker {
                pendingAudio.removeAll(keepingCapacity: true)
                resetUtteranceAccumulator()
            }
            return
        }

        let detected = currentUtteranceLanguage
        let settingsRef = self.settings
        let accepted: Bool = await MainActor.run {
            settingsRef?.accepts(detected) ?? true
        }
        guard g == generation, connState == .connected, !Task.isCancelled else { return }
        if !accepted {
            if sawEndMarker {
                pendingAudio.removeAll(keepingCapacity: true)
                resetUtteranceAccumulator()
            }
            return
        }

        let id = currentCaptionId ?? UUID()
        if currentCaptionId == nil {
            currentCaptionId = id
            phraseStartedAt = Date()
        }
        let started = phraseStartedAt ?? Date()

        let isFinal = sawEndMarker
        let caption = Caption(
            id: id,
            source: source,
            text: textToEmit,
            language: detected,
            isFinal: isFinal,
            startedAt: started,
            updatedAt: Date(),
            speaker: currentSpeaker
        )
        log.debug("soniox emit: isFinal=\(isFinal) id=\(id.uuidString, privacy: .public) text=\"\(textToEmit, privacy: .private)\"")
        captionContinuation.yield(caption)

        // Record the latest text so if <end> arrives in the NEXT frame
        // with empty buffers we can still commit it as final (edge
        // case fallback — new increment-based protocol handling
        // should normally keep finalizedPrefix non-empty).
        lastEmittedText = textToEmit

        if isFinal {
            // Server has committed the utterance. Drop the audio tail
            // so a reconnect doesn't replay already-finalized words.
            pendingAudio.removeAll(keepingCapacity: true)
            resetUtteranceAccumulator()
        }
    }

    /// Reset per-utterance accumulators between phrases. Called from
    /// parseAndEmit on `<end>` and from reset()/close() wholesale.
    private func resetUtteranceAccumulator() {
        currentCaptionId = nil
        phraseStartedAt = nil
        finalizedPrefix = ""
        livePartial = ""
        currentUtteranceLanguage = nil
        lastEmittedText = ""
        // Next utterance re-attributes its speaker from its first
        // labelled token.
        currentSpeaker = nil
    }

    // MARK: - Heartbeat

    private func startHeartbeat() {
        heartbeatLoop?.cancel()
        let myGen = generation
        let interval = heartbeatInterval
        heartbeatLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                guard let self else { return }
                await self.sendHeartbeat(generation: myGen)
            }
        }
    }

    private func sendHeartbeat(generation g: Int) async {
        guard g == generation, connState == .connected, let task else { return }
        let timeout = heartbeatPongTimeout
        let watchdog = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            } catch { return }
            await self?.heartbeatTimedOut(generation: g)
        }
        defer { watchdog.cancel() }
        do {
            try await task.send("{\"type\":\"keepalive\"}")
        } catch {
            guard g == generation, !Task.isCancelled else { return }
            triggerReconnect(reason: "keepalive send failed: \(error.localizedDescription)")
            return
        }
        guard g == generation, connState == .connected, !Task.isCancelled else { return }
        let error = await task.sendPing()
        guard g == generation, connState == .connected, !Task.isCancelled else { return }
        if error != nil { triggerReconnect(reason: "heartbeat failed") }
    }

    private func heartbeatTimedOut(generation g: Int) {
        guard g == generation, connState == .connected else { return }
        triggerReconnect(reason: "heartbeat timeout")
    }

    // MARK: - Helpers

    /// Soniox returns ISO 639-1 (two-letter) codes on the token's
    /// `language` field. Match against our Language rawValue; fall
    /// back to a case-insensitive compare since the server has been
    /// observed to emit either `en` or `EN` depending on model
    /// version.
    private nonisolated static func language(fromCode code: String) -> Language? {
        if let direct = Language(rawValue: code) { return direct }
        let lower = code.lowercased()
        if let lowered = Language(rawValue: lower) { return lowered }
        return Language.allCases.first { $0.rawValue == lower }
    }

    private nonisolated static func parseKeyterms(from raw: String, limit: Int) -> [String] {
        let parts = raw
            .split(separator: ",", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var out: [String] = []
        for term in parts {
            let key = term.lowercased()
            if seen.insert(key).inserted {
                out.append(term)
                if out.count >= limit { break }
            }
        }
        return out
    }

    private nonisolated static func float32ToInt16LE(_ samples: [Float]) -> Data {
        var out = Data(count: samples.count * 2)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count {
                let clamped = max(-1.0, min(1.0, samples[i]))
                dst[i] = Int16(clamped * 32767).littleEndian
            }
        }
        return out
    }
}
