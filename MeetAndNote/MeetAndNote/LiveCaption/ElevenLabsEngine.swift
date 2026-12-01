import Foundation
import OSLog

/// Cloud transcription via ElevenLabs Scribe v2 Realtime over WebSocket.
/// One engine instance = one logical stream that survives any number of
/// WebSocket disconnects: socket dies → we mint a new token, open a new
/// socket, replay un-committed audio, and keep going. The consumer
/// (CaptionStream) sees a single uninterrupted captions AsyncStream.
///
/// Auth flow:
///   1. POST /v1/single-use-token/realtime_scribe with `xi-api-key`.
///      URLSession's HTTP client honors custom headers fine.
///   2. Server returns a short-lived token.
///   3. Open the WebSocket with the token in the URL query string
///      (`?token=…`). URLSession passes URL components through verbatim,
///      so this avoids the WS-handshake-header-strip behaviour where
///      custom `Authorization` headers are silently dropped.
///
/// Wire format:
///   - We send 16 kHz mono Int16 PCM as JSON `input_audio_chunk` messages
///     with the audio base64-encoded in `audio_base_64`.
///   - Server replies with JSON tagged by `message_type`:
///       * "partial_transcript" → interim, keep updating same bubble.
///       * "committed_transcript" / "committed_transcript_with_timestamps"
///         → finalize the current bubble. We use this signal to drop the
///         tail buffer (server has acknowledged everything before this).
///
/// Reconnect strategy (designed for multi-hour sessions):
///   - Tail buffer: every ingested PCM chunk is also appended to a rolling
///     buffer (cap 60s). On `committed_transcript` we clear it. On
///     reconnect we replay the remaining un-committed audio into the new
///     socket so transcription resumes mid-phrase without losing words.
///   - Heartbeat: every 20s we send a WS PING. If the pong doesn't arrive
///     in 10s the socket is dead — trigger reconnect.
///   - Backoff: 0.5s → 1 → 2 → 4 → max 8s with ±20% jitter, infinite
///     retries (until close() is called).
///   - Fatal vs transient: HTTP 401/403 from the token endpoint stops
///     retries (the API key is bad — retrying won't help). Anything else
///     is treated as transient.
actor ElevenLabsEngine: TranscriptionEngine {

    /// Scribe v2 supports 90+ languages. We expose the user-pickable set
    /// here; the full set is available via omitted `language_code` (auto-detect).
    static let supportedLanguages: [Language] = Language.allCases

    private let log = Log.ElevenLabsEngine

    private let source: CaptionSource
    private let apiKey: String
    private let vocabularyHint: String
    /// Request `diarize=true` so transcript words carry a `speaker_id`.
    /// Off by default — adds server-side processing.
    private let diarize: Bool
    private weak var settings: LanguageSettings?

    nonisolated let captions: AsyncStream<Caption>
    nonisolated let events: AsyncStream<EngineEvent>
    private let captionContinuation: AsyncStream<Caption>.Continuation
    private let eventContinuation: AsyncStream<EngineEvent>.Continuation

    private let webSocketFactory: WebSocketFactory
    private let httpClient: HTTPClient
    private var task: WebSocketTransport?
    private var receiveLoop: Task<Void, Never>?
    private var heartbeatLoop: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    /// Heartbeat tuning. Injectable so tests can run subsecond.
    private let heartbeatInterval: TimeInterval
    private let heartbeatPongTimeout: TimeInterval

    private var loadState: WhisperLoadState = .idle

    private var currentCaptionId: UUID?
    private var phraseStartedAt: Date?

    /// Connection lifecycle. `idle` before prepare, `connected` while a
    /// socket is healthy, `reconnecting` during backoff/handshake, `closed`
    /// after explicit close() (no more reconnect attempts).
    private enum ConnState {
        case idle
        case connected
        case reconnecting
        case closed
    }
    private var connState: ConnState = .idle

    /// Bumped on every (re)connect. Receive/heartbeat tasks capture the
    /// generation they were spawned for and exit silently if it changes —
    /// guards against zombie tasks holding references to a cancelled WS.
    private var generation: Int = 0

    /// Whether this session pins a single language (`language_code` set) or
    /// runs auto-detect (`language_code` omitted). In monolingual mode the
    /// per-message responses don't include `language_code` at all, so we
    /// tag every caption with the only language it could be — the one we
    /// requested. In multilingual mode we ask the server for language
    /// detection (`include_language_detection=true`) and read it off
    /// `committed_transcript_with_timestamps` messages — but partial
    /// transcripts never carry `language_code`, so we tag them with a
    /// best-effort fallback (the first selected language by sorted
    /// raw value) so `CaptionTranslator` can produce realtime translations
    /// instead of waiting for the final commit. The first commit overwrites
    /// the caption with the real detected language.
    private enum LanguageMode {
        case monolingual(Language)
        case multilingual(fallback: Language?)
    }
    private var currentLanguageMode: LanguageMode = .multilingual(fallback: nil)

    /// Rolling buffer of un-committed Int16-LE PCM. Grows on every ingest,
    /// truncated to 0 on every committed_transcript message, capped at
    /// 60s of audio (~1.9MB) FIFO-style if the server stops committing.
    private var pendingAudio = Data()
    /// How many leading bytes of `pendingAudio` have already been (re)sent
    /// by the current replay — the tail beyond it can keep growing while
    /// a replay `send` is still in flight. Mirrors Soniox's cursor;
    /// without it, audio ingested during the replay window was buffered
    /// but never sent, leaving a silent hole in the transcript.
    private var replayOffset = 0
    private static let pendingAudioCapBytes = 60 * 16_000 * 2  // 60s @ 16kHz Int16

    /// Throttle for "send failed" log spam during the moment between socket
    /// death and the reconnect kicking in.
    private var lastSendErrorLogAt: Date?

    /// Monotonic timestamp (via `CACurrentMediaTime`-equivalent `Date`)
    /// of when the current WebSocket successfully handshook. Used by the
    /// reconnect loop to detect "fast flap" — sockets that open and get
    /// killed by the server within a couple of seconds. Those are not
    /// network blips; they almost always mean the credentials or request
    /// shape are rejected post-handshake (e.g. API key lacks STT scope,
    /// account quota exceeded, workspace mismatch), and infinite
    /// reconnects just hide the real error from the user. Nil whenever
    /// we're not currently .connected.
    private var connectedAt: Date?

    /// Last recv/send/heartbeat error that moved us out of .connected.
    /// Carried into the final `.failed(_)` message when we give up on
    /// reconnects, so the user sees the actual failure cause (not just
    /// "ElevenLabs rejected the connection").
    private var lastDisconnectReason: String?

    /// How many consecutive fast-flaps (open → die within 2s) we've
    /// seen in the current reconnect loop. Reset on a healthy connect
    /// (lived ≥ fastFlapThreshold seconds).
    private var fastFlapCount: Int = 0
    private static let fastFlapWindowSeconds: TimeInterval = 2.0
    private static let fastFlapLimit: Int = 3

    init(
        source: CaptionSource,
        apiKey: String,
        vocabularyHint: String = "",
        diarize: Bool = false,
        settings: LanguageSettings,
        webSocketFactory: WebSocketFactory? = nil,
        httpClient: HTTPClient? = nil,
        heartbeatInterval: TimeInterval = 20,
        heartbeatPongTimeout: TimeInterval = 10
    ) {
        self.source = source
        self.apiKey = apiKey
        self.vocabularyHint = vocabularyHint
        self.diarize = diarize
        self.settings = settings
        self.heartbeatInterval = heartbeatInterval
        self.heartbeatPongTimeout = heartbeatPongTimeout

        if let webSocketFactory, let httpClient {
            self.webSocketFactory = webSocketFactory
            self.httpClient = httpClient
        } else {
            let config = URLSessionConfiguration.default
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest = 30
            let session = URLSession(configuration: config)
            self.webSocketFactory = webSocketFactory ?? URLSessionWebSocketFactory(session: session)
            self.httpClient = httpClient ?? URLSessionHTTPClient(session: session)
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
            loadState = .failed("ElevenLabs API key is not set. Open Settings → Speech Recognition and paste your key.")
            connState = .closed
            return
        }

        loadState = .loading(progress: 0, message: "Connecting to ElevenLabs…")

        let outcome = await connectOnce()
        switch outcome {
        case .success:
            connState = .connected
            loadState = .ready
            startHeartbeat()
        case .fatal(let message):
            loadState = .failed(message)
            connState = .closed
        case .transient(let message):
            // First connect failed but the error class is recoverable
            // (network, server hiccup). Don't surface as failed — kick
            // off the reconnect loop and let the user see captions appear
            // as soon as the network returns. The reconnect loop itself
            // detects "fast flap" scenarios (WS keeps dying within 2s of
            // open) and upgrades them to `.failed(_)` after a few tries
            // so the user doesn't stare at a frozen HUD indefinitely.
            log.error("elevenlabs initial connect transient: \(message, privacy: .public); reconnecting…")
            lastDisconnectReason = message
            loadState = .ready
            connState = .reconnecting
            startReconnectLoop()
        }
    }

    func reset() {
        currentCaptionId = nil
        phraseStartedAt = nil
        pendingAudio.removeAll(keepingCapacity: true)
        replayOffset = 0
    }

    func close() {
        connState = .closed
        receiveLoop?.cancel()
        receiveLoop = nil
        heartbeatLoop?.cancel()
        heartbeatLoop = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        if let task {
            task.cancel(closeCode: .normalClosure, reason: nil)
        }
        task = nil
        pendingAudio.removeAll(keepingCapacity: false)
        replayOffset = 0
        connectedAt = nil
        lastDisconnectReason = nil
        fastFlapCount = 0
        // ONLY place that closes the captions stream — receive errors
        // trigger reconnect, not stream termination.
        captionContinuation.finish()
        eventContinuation.finish()
    }

    // MARK: - Connect

    private enum ConnectOutcome {
        case success
        /// Don't retry — API key is rejected etc.
        case fatal(String)
        /// Retry with backoff — network down, WS open failure, server 5xx.
        case transient(String)
    }

    /// One-shot: token → WebSocket → start receive loop. Caller decides
    /// what to do with the outcome (mark connected / start reconnect loop).
    private func connectOnce() async -> ConnectOutcome {
        // Step 1: mint a fresh single-use token. Each WS handshake needs
        // its own — the previous one is consumed.
        let tokenResult = await fetchSingleUseToken()
        let token: String
        switch tokenResult {
        case .success(let t):
            token = t
        case .failure(let problem):
            return problem.fatal ? .fatal(problem.message) : .transient(problem.message)
        }

        // Step 2: read the language chips (MainActor hop) and map.
        let settingsRef = self.settings
        let selected: Set<Language> = await MainActor.run {
            settingsRef?.selectedLanguages ?? [.en]
        }
        let (langCode, mode) = Self.elevenlabsLanguage(for: selected)
        self.currentLanguageMode = mode

        // Step 3: build the WebSocket URL.
        var components = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "token",            value: token),
            URLQueryItem(name: "model_id",         value: "scribe_v2_realtime"),
            URLQueryItem(name: "audio_format",     value: "pcm_16000"),
            URLQueryItem(name: "commit_strategy",  value: "vad"),
            URLQueryItem(name: "no_verbatim",      value: "true"),
        ]
        if let langCode {
            items.append(URLQueryItem(name: "language_code", value: langCode))
        }
        if case .multilingual = mode {
            // Without this flag the server never includes language_code in
            // transcript messages, so we'd have no way to tell which language
            // each caption is. Only meaningful when we let the server detect.
            items.append(URLQueryItem(name: "include_language_detection", value: "true"))
        }
        let keyterms = Self.parseKeyterms(from: vocabularyHint, limit: 50, maxLen: 20)
        for term in keyterms {
            items.append(URLQueryItem(name: "keyterms", value: term))
        }
        if diarize {
            // Speaker labels per word — folded into a caption-level
            // majority speaker when a transcript message carries words.
            items.append(URLQueryItem(name: "diarize", value: "true"))
        }
        components.queryItems = items
        guard let url = components.url else {
            return .fatal("Internal: failed to build ElevenLabs URL")
        }

        // Bump generation BEFORE installing the new task, so any straggler
        // task from the previous socket sees a stale generation and exits.
        generation &+= 1
        let myGen = generation

        let newTask = webSocketFactory.open(url: url, protocols: [])
        self.task = newTask
        self.connectedAt = Date()

        log.info("elevenlabs websocket opened: source=\(self.source.rawValue, privacy: .public) lang=\(langCode ?? "auto", privacy: .public) keyterms=\(keyterms.count) gen=\(myGen)")

        receiveLoop = Task { [weak self] in
            await self?.runReceiveLoop(generation: myGen)
        }

        // Step 4: replay anything we held back during the disconnect.
        // Done BEFORE returning .success so the caller can flip to
        // .connected and ingest() can immediately start streaming new
        // audio without races.
        await flushPendingAudio(generation: myGen)

        return .success
    }

    // MARK: - Reconnect

    private func startReconnectLoop() {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            await self?.runReconnectLoop()
        }
    }

    private func runReconnectLoop() async {
        var attempt = 0
        while !Task.isCancelled {
            // Bail if state moved to .closed (user pressed Stop) or
            // somehow back to .connected (impossible from here, but defensive).
            if connState != .reconnecting { return }

            let delay = Self.backoffDelay(attempt: attempt)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if connState != .reconnecting { return }

            let outcome = await connectOnce()
            switch outcome {
            case .success:
                connState = .connected
                log.info("elevenlabs reconnected after attempt \(attempt + 1) (delay≈\(String(format: "%.1f", delay))s)")
                startHeartbeat()
                // New server-side session → diarization numbering
                // restarts. Let the coordinator reset the speaker
                // namespace and mark the boundary in the timeline.
                eventContinuation.yield(.streamResumed)
                return
            case .fatal(let msg):
                log.error("elevenlabs reconnect fatal: \(msg, privacy: .public)")
                loadState = .failed(msg)
                connState = .closed
                return
            case .transient(let msg):
                attempt += 1
                lastDisconnectReason = msg
                if attempt == 1 || attempt % 5 == 0 {
                    log.error("elevenlabs reconnect attempt \(attempt) failed: \(msg, privacy: .public)")
                }
                // Fast-flap detection: if we keep getting killed within
                // ~2s of each successful handshake, the problem isn't the
                // network — the server is actively rejecting us (missing
                // scope, quota, workspace mismatch). Give up after a few
                // tries and surface the actual recv error to the user.
                if fastFlapCount >= Self.fastFlapLimit {
                    let detail = lastDisconnectReason ?? msg
                    let composed = "ElevenLabs kept closing the connection right after each handshake (\(fastFlapCount) fast disconnects). This usually means the API key is missing Speech-to-Text permission, the account quota is exhausted, or the workspace doesn't have Scribe v2 access. Server said: \(detail)"
                    log.error("elevenlabs fast-flap limit reached: \(composed, privacy: .public)")
                    loadState = .failed(composed)
                    connState = .closed
                    return
                }
            }
        }
    }

    /// 0.5 → 1 → 2 → 4 → 8 (capped) with ±20% jitter.
    private nonisolated static func backoffDelay(attempt: Int) -> Double {
        let base = min(8.0, 0.5 * pow(2.0, Double(attempt)))
        let jitter = Double.random(in: 0.8...1.2)
        return base * jitter
    }

    /// Idempotent: triggers a reconnect if we're currently .connected.
    /// Calls from .reconnecting / .closed are no-ops.
    private func triggerReconnect(reason: String) {
        guard connState == .connected else { return }
        log.error("elevenlabs disconnected: \(reason, privacy: .public); reconnecting…")
        // Fast-flap bookkeeping: did the socket die within fastFlapWindowSeconds
        // of handshake? If so, the server is actively rejecting us — bump
        // the counter so the reconnect loop can give up after a few tries.
        if let openedAt = connectedAt {
            let liveFor = Date().timeIntervalSince(openedAt)
            if liveFor < Self.fastFlapWindowSeconds {
                fastFlapCount += 1
            } else {
                fastFlapCount = 0 // socket lived long enough; count reset
            }
        }
        connectedAt = nil
        lastDisconnectReason = reason
        connState = .reconnecting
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

    // MARK: - Token

    private struct TokenResponse: Decodable {
        let token: String?
        let access_token: String?
        var value: String? { token ?? access_token }
    }

    private struct TokenError: Error {
        let message: String
        let fatal: Bool
    }

    private func fetchSingleUseToken() async -> Result<String, TokenError> {
        guard let url = URL(string: "https://api.elevenlabs.io/v1/single-use-token/realtime_scribe") else {
            return .failure(TokenError(message: "Internal: failed to build token URL", fatal: true))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.httpBody = "{}".data(using: .utf8)

        do {
            let (data, response) = try await httpClient.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failure(TokenError(message: "ElevenLabs returned a non-HTTP response.", fatal: false))
            }
            // ElevenLabs returns rich JSON errors like
            //   {"detail":{"status":"missing_permissions","message":"The API key you used is missing the permission user_read…"}}
            // Surfacing that `message` verbatim is massively more useful
            // than a bare "HTTP 401" because it tells the user exactly
            // what to fix (regenerate key with correct scope, top up
            // credits, switch workspace, etc.).
            let serverDetail = Self.parseElevenLabsErrorDetail(data: data)
            if http.statusCode == 401 {
                let detail = serverDetail ?? "the API key was rejected"
                return .failure(TokenError(
                    message: "ElevenLabs rejected the API key (HTTP 401): \(detail). Open Settings → Speech Recognition and paste a new key with Speech-to-Text permission from elevenlabs.io → API Keys.",
                    fatal: true
                ))
            }
            if http.statusCode == 403 {
                let detail = serverDetail ?? "permission denied"
                return .failure(TokenError(
                    message: "ElevenLabs refused access (HTTP 403): \(detail). Check that the API key's workspace has Scribe v2 Realtime enabled.",
                    fatal: true
                ))
            }
            if http.statusCode == 429 {
                let detail = serverDetail ?? "rate limited"
                return .failure(TokenError(
                    message: "ElevenLabs rate-limited us (HTTP 429): \(detail). Wait a minute or upgrade your plan.",
                    fatal: false
                ))
            }
            if !(200..<300).contains(http.statusCode) {
                let detail = serverDetail ?? (String(data: data, encoding: .utf8).map { String($0.prefix(200)) } ?? "")
                // 5xx and other unknowns: treat as transient (will retry
                // with backoff). 4xx that isn't 401/403/429 we also
                // retry — if it's structural the user will see it via
                // the fast-flap detector after a few tries.
                return .failure(TokenError(
                    message: "ElevenLabs token endpoint HTTP \(http.statusCode): \(detail)",
                    fatal: false
                ))
            }
            let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
            guard let token = decoded.value, !token.isEmpty else {
                let body = String(data: data, encoding: .utf8) ?? ""
                return .failure(TokenError(message: "ElevenLabs token response missing `token` field. Body: \(body.prefix(200))", fatal: true))
            }
            return .success(token)
        } catch {
            return .failure(TokenError(message: "Network error talking to ElevenLabs: \(error.localizedDescription)", fatal: false))
        }
    }

    /// Pulls the human-readable error message out of ElevenLabs's error
    /// JSON. Their shape is `{"detail": {"status": "...", "message": "..."}}`
    /// but sometimes `detail` is just a string, so handle both. Returns
    /// nil when the body isn't the expected shape (don't fabricate a
    /// detail — caller will fall back to the raw body prefix).
    private nonisolated static func parseElevenLabsErrorDetail(data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let detailStr = obj["detail"] as? String {
            return detailStr
        }
        if let detailObj = obj["detail"] as? [String: Any] {
            let msg = detailObj["message"] as? String
            let status = detailObj["status"] as? String
            switch (msg, status) {
            case let (m?, s?): return "\(m) [\(s)]"
            case let (m?, nil): return m
            case let (nil, s?): return s
            default: return nil
            }
        }
        if let msg = obj["message"] as? String {
            return msg
        }
        return nil
    }

    // MARK: - Ingest

    func ingest(_ samples: [Float]) async {
        guard !samples.isEmpty else { return }
        guard connState != .closed && connState != .idle else { return }

        let pcm = Self.float32ToInt16LE(samples)

        // ALWAYS append to pending buffer first. If the socket is mid-flap
        // we'll replay this from flushPendingAudio on reconnect.
        pendingAudio.append(pcm)
        if pendingAudio.count > Self.pendingAudioCapBytes {
            // Trim in one large cut instead of a per-chunk slide: once the
            // buffer sits at the cap, the old removeFirst(excess ≈ 320 B)
            // copied the remaining ~1.9 MB on EVERY ingest — up to ~100
            // chunks/s whenever the server stops committing (pure silence
            // sends no committed_transcript at all). A half-cap cut
            // amortizes to O(1) per byte and the buffer stays within
            // 30–60 s.
            let excess = pendingAudio.count - Self.pendingAudioCapBytes / 2
            pendingAudio.removeFirst(excess)
            replayOffset = max(0, replayOffset - excess)
        }

        // Only attempt to send when we believe the socket is alive.
        guard connState == .connected, let task else { return }

        guard let payload = Self.makeChunkEnvelope(pcm: pcm) else { return }
        do {
            try await task.send(payload)
        } catch {
            // Throttle log: one line per second max during a flap.
            let now = Date()
            if lastSendErrorLogAt.map({ now.timeIntervalSince($0) >= 1.0 }) ?? true {
                log.error("elevenlabs send failed: \(error.localizedDescription, privacy: .public)")
                lastSendErrorLogAt = now
            }
            triggerReconnect(reason: "send failed: \(error.localizedDescription)")
        }
    }

    /// Replay un-committed audio after a fresh socket is open. Audio
    /// keeps arriving (and appending to `pendingAudio`) while each send
    /// is in flight, so the loop re-checks the cursor after every send:
    /// the old single-snapshot flush dropped whatever was ingested
    /// between the snapshot and `connState = .connected`, which the
    /// server never saw — a silent hole in the transcript. Each send is
    /// one input_audio_chunk envelope (the 60s cap of ~1.9MB fits well
    /// under any reasonable WS frame limit).
    private func flushPendingAudio(generation g: Int) async {
        // Always start from the head of the buffer: while connected,
        // everything in `pendingAudio` was already sent once, and the
        // replay's job is to re-send the whole un-acked tail on the NEW
        // socket (a stale cursor from an earlier flush would skip it).
        replayOffset = 0
        while g == generation, let task {
            guard replayOffset < pendingAudio.count else { return }
            let pcm = Data(pendingAudio.dropFirst(replayOffset))
            replayOffset = pendingAudio.count
            guard let payload = Self.makeChunkEnvelope(pcm: pcm) else { return }
            do {
                try await task.send(payload)
                log.info("elevenlabs replayed \(pcm.count) bytes of pending audio after reconnect")
            } catch {
                log.error("elevenlabs replay failed: \(error.localizedDescription, privacy: .public)")
                // Don't clear pendingAudio — next reconnect will try again.
                return
            }
        }
    }

    private nonisolated static func makeChunkEnvelope(pcm: Data) -> String? {
        let b64 = pcm.base64EncodedString()
        let envelope: [String: Any] = [
            "message_type": "input_audio_chunk",
            "audio_base_64": b64,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: envelope) else { return nil }
        return String(data: data, encoding: .utf8)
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
        // Stale generation means a newer socket already took over; this
        // task is just shutting down. Don't trigger another reconnect.
        guard g == generation else { return }
        triggerReconnect(reason: "recv failed: \(error.localizedDescription)")
    }

    private func handle(message: WebSocketTransportMessage, generation g: Int) async {
        guard g == generation else { return }
        switch message {
        case .string(let text):
            await parseAndEmit(json: text)
        case .data(let data):
            if let s = String(data: data, encoding: .utf8) {
                await parseAndEmit(json: s)
            }
        }
    }

    private struct ELMessage: Decodable {
        let message_type: String?
        let text: String?
        let language_code: String?
        /// Present when diarize=true — transcript messages may carry
        /// per-word speaker labels. Optional both ways so non-diarized
        /// messages (and older API revisions) keep decoding.
        let words: [ELWord]?
    }

    private struct ELWord: Decodable {
        let text: String?
        let word: String?
        let speaker_id: Int?
    }

    /// Caption-level speaker for a diarized message: the speaker whose
    /// words cover the most characters. nil when the message carries no
    /// usable word list.
    private static func majoritySpeaker(of words: [ELWord]?) -> Int? {
        guard let words, !words.isEmpty else { return nil }
        var tally: [Int: Int] = [:]
        for word in words {
            guard let speaker = word.speaker_id else { continue }
            let label = word.text ?? word.word ?? ""
            tally[speaker, default: 0] += max(label.count, 1)
        }
        return tally.max { $0.value < $1.value }?.key
    }

    private func parseAndEmit(json: String) async {
        guard let data = json.data(using: .utf8) else { return }
        let decoded: ELMessage
        do {
            decoded = try JSONDecoder().decode(ELMessage.self, from: data)
        } catch {
            return
        }
        let type = decoded.message_type ?? ""

        // Server has acknowledged everything up to this point. Drop the
        // tail buffer so we don't replay already-transcribed audio on the
        // next reconnect. BEFORE the empty-text guard: a commit with no
        // text is exactly the "speaker went silent" case, and skipping
        // the clear let the buffer grow to its 60 s cap, after which
        // every ingest paid an O(cap) removeFirst copy.
        if type == "committed_transcript" || type == "committed_transcript_with_timestamps" {
            pendingAudio.removeAll(keepingCapacity: true)
            replayOffset = 0
        }

        let text = (decoded.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let isFinal: Bool
        switch type {
        case "partial_transcript":
            isFinal = false
        case "committed_transcript", "committed_transcript_with_timestamps":
            isFinal = true
        default:
            return
        }

        let detected: Language? = {
            switch currentLanguageMode {
            case .monolingual(let lang):
                // Server omits language_code in single-language sessions.
                // We requested exactly this language — every caption is it.
                return lang
            case .multilingual(let fallback):
                // Only `committed_transcript_with_timestamps` carries
                // `language_code` (and only when include_language_detection
                // is on). For partials we use the configured fallback so
                // the translator can produce realtime translations; the
                // first commit overwrites caption.language with the real
                // detection result.
                if let lc = decoded.language_code?.lowercased() {
                    return Self.captionLanguage(fromIsoCode: lc)
                }
                return fallback
            }
        }()

        let settingsRef = self.settings
        let accepted: Bool = await MainActor.run {
            settingsRef?.accepts(detected) ?? true
        }
        if !accepted { return }

        let id = currentCaptionId ?? UUID()
        if currentCaptionId == nil {
            currentCaptionId = id
            phraseStartedAt = Date()
        }
        let started = phraseStartedAt ?? Date()

        let caption = Caption(
            id: id,
            source: source,
            text: text,
            language: detected,
            isFinal: isFinal,
            startedAt: started,
            updatedAt: Date(),
            speaker: Self.majoritySpeaker(of: decoded.words)
        )
        captionContinuation.yield(caption)

        if isFinal {
            currentCaptionId = nil
            phraseStartedAt = nil
        }
    }

    // MARK: - Heartbeat

    /// Active probing: send a WS PING every 20s and treat a missing pong
    /// (or a send error on the ping itself) as a dead socket. Without this,
    /// home/corporate routers that drop idle TCP after ~60-120s of silence
    /// stay "successfully open" on our side until the user speaks again,
    /// at which point we'd lose those words.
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

        // Race the ping completion against a heartbeat-timeout. We use a
        // TaskGroup of Bool returns so a single first-result wins; the
        // loser is cancelled.
        let alive = await withTaskGroup(of: Bool.self) { group -> Bool in
            group.addTask {
                let err = await task.sendPing()
                return err == nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        if !alive {
            // Don't double-trigger if a recv error already moved us out
            // of .connected during the 10s race.
            if connState == .connected, g == generation {
                triggerReconnect(reason: "heartbeat timeout")
            }
        }
    }

    // MARK: - Helpers

    /// Scribe v2 uses ISO 639-3 codes. When exactly one language is selected,
    /// lock decoding to it; with 0/2+ selected, omit the parameter and let
    /// the server auto-detect across its full 90+ supported languages.
    ///
    /// Returns the wire-format `language_code` (or nil when auto-detect) and
    /// the matching `LanguageMode`. For multilingual mode we also pick a
    /// best-effort fallback language (first sorted entry of the selection)
    /// so partial transcripts — which never carry `language_code` — still
    /// arrive with a guess the translator can act on.
    private nonisolated static func elevenlabsLanguage(
        for selected: Set<Language>
    ) -> (code: String?, mode: LanguageMode) {
        if selected.count == 1, let only = selected.first {
            return (only.iso639_3, .monolingual(only))
        }
        let fallback = selected.sorted { $0.rawValue < $1.rawValue }.first
        return (nil, .multilingual(fallback: fallback))
    }

    private nonisolated static func captionLanguage(fromIsoCode code: String) -> Language? {
        // Try ISO 639-1 first; fall back to matching against ISO 639-3.
        if let lang = Language(rawValue: code) { return lang }
        return Language.allCases.first { $0.iso639_3 == code }
    }

    private nonisolated static func parseKeyterms(from raw: String, limit: Int, maxLen: Int) -> [String] {
        let parts = raw
            .split(separator: ",", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= maxLen }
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
