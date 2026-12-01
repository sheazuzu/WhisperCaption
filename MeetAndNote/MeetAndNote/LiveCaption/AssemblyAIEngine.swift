import Foundation
import OSLog

/// Cloud transcription via AssemblyAI Universal-Streaming v3 over
/// WebSocket. One engine instance = one logical stream that survives
/// any number of WebSocket disconnects: socket dies → open new socket,
/// replay un-finalised audio, keep going. The consumer sees a single
/// uninterrupted captions `AsyncStream`.
///
/// Auth: AssemblyAI accepts the API key in the WS upgrade's
/// `Authorization` header verbatim (NOT `Bearer <key>` — just the key).
/// URLSessionWebSocketTask strips custom headers only when the socket
/// is opened via `webSocketTask(with: URL, ...)`; passing a URLRequest
/// with the headers set keeps them. Our WebSocketFactory has an
/// `open(url:headers:)` overload for exactly this reason.
///
/// Wire format:
///   - We send 16 kHz mono Int16 LE PCM as binary frames.
///   - Server streams JSON text frames:
///       * `{"type":"Begin","id":"...","expires_at":N}` → handshake OK.
///       * `{"type":"Turn","transcript":"...","end_of_turn":bool,"turn_order":N,
///          "turn_is_formatted":bool}` → caption update. A turn is complete
///         only where `end_of_turn` AND `turn_is_formatted` are both true;
///         an unformatted final is followed by a same-`turn_order` re-send
///         carrying the formatted transcript, which SUPERSEDES it (render
///         the latest transcript, never append). Our `isFinal` follows
///         that rule; caption identity follows `turn_order`.
///       * `{"type":"Termination",...}` → server-initiated close.
///       * `{"type":"Error","error":"..."}` → fatal server error.
///
/// Language: Universal-Streaming currently only covers English. The UI
/// surfaces `[.en]` from `supportedLanguages` and the settings page
/// shows an "English only" badge next to the engine choice.
///
/// Reconnect strategy: shared pattern with ElevenLabsEngine (see that
/// file's header for the full rationale — tail buffer, heartbeat,
/// backoff, generation counter, fast-flap detection). AssemblyAI-
/// specific differences:
///   - Auth is a header, not a token endpoint.
///   - Send is raw binary PCM, not JSON-wrapped base64.
///   - No separate pre-flight; the handshake itself fails fast on
///     a bad key (HTTP 401 → URLSession surfaces as a receive error
///     within milliseconds), and the fast-flap detector elevates to
///     `.failed` after 3 immediate rejections.
actor AssemblyAIEngine: TranscriptionEngine {

    /// Universal-Streaming v3 is English-only as of 2026.
    static let supportedLanguages: [Language] = [.en]

    private let log = Log.AssemblyAIEngine

    private let source: CaptionSource
    private let apiKey: String
    private let vocabularyHint: String
    private weak var settings: LanguageSettings?

    nonisolated let captions: AsyncStream<Caption>
    private let captionContinuation: AsyncStream<Caption>.Continuation

    private let webSocketFactory: WebSocketFactory
    private var task: WebSocketTransport?
    private var receiveLoop: Task<Void, Never>?
    private var heartbeatLoop: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?

    private let heartbeatInterval: TimeInterval
    private let heartbeatPongTimeout: TimeInterval

    private var loadState: WhisperLoadState = .idle

    private var currentCaptionId: UUID?
    private var phraseStartedAt: Date?
    /// `turn_order` of the newest Turn message seen. v3 keys turns by it
    /// and guarantees all messages of a turn arrive before the next
    /// turn's first message; a formatted re-send of a completed turn
    /// carries the SAME `turn_order` and SUPERSEDES the earlier
    /// unformatted final. Caption identity therefore follows turn_order —
    /// a fresh caption id is minted only when the turn actually advances
    /// (or, on legacy servers with no turn_order, on end_of_turn).
    /// Without this, the formatted re-send opened a duplicate bubble and
    /// the chat showed the utterance twice.
    private var currentTurnOrder: Int?

    private enum ConnState {
        case idle
        case connected
        case reconnecting
        case closed
    }
    private var connState: ConnState = .idle
    private var generation: Int = 0

    /// Rolling buffer of un-finalised Int16-LE PCM. Cleared on each
    /// `end_of_turn=true`. Capped at 60s (~1.9 MB) FIFO so an abnormal
    /// server stall can't swamp memory.
    private var pendingAudio = Data()
    /// How many leading bytes of `pendingAudio` have already been (re)sent
    /// by the current replay — the tail beyond it can keep growing while
    /// a replay `send` is still in flight. Mirrors Soniox's cursor;
    /// without it, audio ingested during the replay window was buffered
    /// but never sent, leaving a silent hole in the transcript.
    private var replayOffset = 0
    private static let pendingAudioCapBytes = 60 * 16_000 * 2

    private var lastSendErrorLogAt: Date?

    /// When the current WebSocket handshook successfully. Used by the
    /// fast-flap detector in `triggerReconnect` — if the socket died
    /// within `fastFlapWindowSeconds` of opening, the server is
    /// actively rejecting us (bad key, scope missing, account suspended).
    /// Three consecutive fast-flaps elevate the next reconnect outcome
    /// to `.failed(...)` so the HUD stops showing "Waiting for audio"
    /// forever and surfaces the real reason instead.
    private var connectedAt: Date?

    /// Last recv/send error that moved us out of `.connected`. Carried
    /// into the terminal `.failed(_)` message after the fast-flap limit
    /// is hit, so the user sees what the server actually said.
    private var lastDisconnectReason: String?

    private var fastFlapCount: Int = 0
    private static let fastFlapWindowSeconds: TimeInterval = 2.0
    private static let fastFlapLimit: Int = 3

    init(
        source: CaptionSource,
        apiKey: String,
        vocabularyHint: String = "",
        settings: LanguageSettings,
        webSocketFactory: WebSocketFactory? = nil,
        heartbeatInterval: TimeInterval = 20,
        heartbeatPongTimeout: TimeInterval = 10
    ) {
        self.source = source
        self.apiKey = apiKey
        self.vocabularyHint = vocabularyHint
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
    }

    func loadStateSnapshot() -> WhisperLoadState { loadState }

    // MARK: - Lifecycle

    func prepare() async {
        guard connState == .idle else { return }
        guard !apiKey.isEmpty else {
            loadState = .failed("AssemblyAI API key is not set. Open Settings → Speech Recognition and paste your key from assemblyai.com → Dashboard → API Keys.")
            connState = .closed
            return
        }

        loadState = .loading(progress: 0, message: "Connecting to AssemblyAI…")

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
            // Initial transient failure (network blip, slow server).
            // Flip to reconnecting and let the loop keep trying — the
            // fast-flap detector promotes repeated instant kills to
            // `.failed` so the HUD surfaces the real cause.
            log.error("assemblyai initial connect transient: \(message, privacy: .public); reconnecting…")
            lastDisconnectReason = message
            loadState = .ready
            connState = .reconnecting
            startReconnectLoop()
        }
    }

    func reset() {
        currentCaptionId = nil
        phraseStartedAt = nil
        currentTurnOrder = nil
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
            // Polite server-side flush before yanking.
            Task {
                try? await task.send("{\"type\":\"Terminate\"}")
                task.cancel(closeCode: .normalClosure, reason: nil)
            }
        }
        task = nil
        pendingAudio.removeAll(keepingCapacity: false)
        replayOffset = 0
        connectedAt = nil
        lastDisconnectReason = nil
        fastFlapCount = 0
        captionContinuation.finish()
    }

    // MARK: - Connect

    private enum ConnectOutcome {
        case success
        case fatal(String)
        case transient(String)
    }

    private func connectOnce() async -> ConnectOutcome {
        // Universal-Streaming v3 only speaks English, so we don't bother
        // reading the language picker — the UI already warns the user
        // when they've selected anything else.
        var components = URLComponents(string: "wss://streaming.assemblyai.com/v3/ws")!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "sample_rate",  value: "16000"),
            URLQueryItem(name: "encoding",     value: "pcm_s16le"),
            // Server-formatted turns (punctuation, casing) in `transcript`.
            // When false we'd have to format partials ourselves.
            URLQueryItem(name: "format_turns", value: "true"),
        ]
        // Vocabulary boost. v3's parameter is `keyterms_prompt`: a
        // JSON-encoded array of terms, max 100 entries, each ≤ 50 chars.
        // (`word_boost` is the v2 parameter — v3 silently ignores
        // unrecognized query params, so it never applied.)
        let boost = Self.parseKeyterms(from: vocabularyHint, limit: 100, maxLen: 50)
        if !boost.isEmpty,
           let json = try? JSONEncoder().encode(boost),
           let str = String(data: json, encoding: .utf8) {
            items.append(URLQueryItem(name: "keyterms_prompt", value: str))
        }
        components.queryItems = items
        guard let url = components.url else {
            return .fatal("Internal: failed to build AssemblyAI URL")
        }

        generation &+= 1
        let myGen = generation
        // A new socket = a new server-side session: `turn_order` numbering
        // restarts from 0. Forget the old session's counter or every
        // replayed-audio turn below it would look stale and get dropped.
        currentTurnOrder = nil

        // Header-based auth. AssemblyAI expects the raw key, not Bearer.
        let newTask = webSocketFactory.open(url: url, headers: [
            "Authorization": apiKey,
        ])
        self.task = newTask
        self.connectedAt = Date()

        log.info("assemblyai websocket opened: source=\(self.source.rawValue, privacy: .public) keyterms=\(boost.count) gen=\(myGen)")

        receiveLoop = Task { [weak self] in
            await self?.runReceiveLoop(generation: myGen)
        }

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
            if connState != .reconnecting { return }
            let delay = Self.backoffDelay(attempt: attempt)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if connState != .reconnecting { return }

            let outcome = await connectOnce()
            switch outcome {
            case .success:
                connState = .connected
                log.info("assemblyai reconnected after attempt \(attempt + 1) (delay≈\(String(format: "%.1f", delay))s)")
                startHeartbeat()
                return
            case .fatal(let msg):
                log.error("assemblyai reconnect fatal: \(msg, privacy: .public)")
                loadState = .failed(msg)
                connState = .closed
                return
            case .transient(let msg):
                attempt += 1
                lastDisconnectReason = msg
                if attempt == 1 || attempt % 5 == 0 {
                    log.error("assemblyai reconnect attempt \(attempt) failed: \(msg, privacy: .public)")
                }
                // Fast-flap guard: if the handshake keeps succeeding but
                // the socket dies within ~2s each time, the server is
                // rejecting us post-handshake (bad key, no streaming
                // credit, account disabled). Elevate to `.failed` so
                // the engine health monitor in CaptionStream surfaces
                // the reason to the HUD.
                if fastFlapCount >= Self.fastFlapLimit {
                    let detail = lastDisconnectReason ?? msg
                    let composed = "AssemblyAI kept closing the connection right after each handshake (\(fastFlapCount) fast disconnects). This usually means the API key is wrong/expired, the account has no real-time streaming credit, or the plan doesn't include Universal-Streaming. Server said: \(detail)"
                    log.error("assemblyai fast-flap limit reached: \(composed, privacy: .public)")
                    loadState = .failed(composed)
                    connState = .closed
                    return
                }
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
        log.error("assemblyai disconnected: \(reason, privacy: .public); reconnecting…")
        if let openedAt = connectedAt {
            let liveFor = Date().timeIntervalSince(openedAt)
            if liveFor < Self.fastFlapWindowSeconds {
                fastFlapCount += 1
            } else {
                fastFlapCount = 0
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
        // Fast-flap guard. `connectOnce()` reports `.success` as soon as the
        // socket is opened (before the server accepts the key), so a bad key
        // shows up here as a string of fast disconnects, never as `.transient`.
        if fastFlapCount >= Self.fastFlapLimit {
            let composed = "AssemblyAI kept closing the connection right after each handshake (\(fastFlapCount) fast disconnects). This usually means the API key is wrong/expired, the account has no real-time streaming credit, or the plan doesn't include Universal-Streaming. Server said: \(reason)"
            log.error("assemblyai fast-flap limit reached: \(composed, privacy: .public)")
            reconnectTask?.cancel()
            reconnectTask = nil
            loadState = .failed(composed)
            connState = .closed
            return
        }
        startReconnectLoop()
    }

    // MARK: - Ingest

    func ingest(_ samples: [Float]) async {
        guard !samples.isEmpty else { return }
        guard connState != .closed && connState != .idle else { return }

        let pcm = Self.float32ToInt16LE(samples)

        pendingAudio.append(pcm)
        if pendingAudio.count > Self.pendingAudioCapBytes {
            // Trim in one large cut instead of a per-chunk slide: once the
            // buffer sits at the cap, the old removeFirst(excess ≈ 320 B)
            // copied the remaining ~1.9 MB on EVERY ingest — up to ~100
            // chunks/s whenever the server stops finalizing (pure silence
            // sends no end_of_turn at all). A half-cap cut amortizes to
            // O(1) per byte and the buffer stays within 30–60 s.
            let excess = pendingAudio.count - Self.pendingAudioCapBytes / 2
            pendingAudio.removeFirst(excess)
            replayOffset = max(0, replayOffset - excess)
        }

        guard connState == .connected, let task else { return }
        do {
            try await task.send(pcm)
        } catch {
            let now = Date()
            if lastSendErrorLogAt.map({ now.timeIntervalSince($0) >= 1.0 }) ?? true {
                log.error("assemblyai send failed: \(error.localizedDescription, privacy: .public)")
                lastSendErrorLogAt = now
            }
            triggerReconnect(reason: "send failed: \(error.localizedDescription)")
        }
    }

    /// Replay the un-finalised tail onto a freshly opened socket. Audio
    /// keeps arriving (and appending to `pendingAudio`) while each send
    /// is in flight, so the loop re-checks the cursor after every send:
    /// the old single-snapshot flush dropped whatever was ingested
    /// between the snapshot and `connState = .connected`, which the
    /// server never saw — a silent hole in the transcript.
    private func flushPendingAudio(generation g: Int) async {
        // Always start from the head of the buffer: while connected,
        // everything in `pendingAudio` was already sent once, and the
        // replay's job is to re-send the whole un-acked tail on the NEW
        // socket (a stale cursor from an earlier flush would skip it).
        replayOffset = 0
        while g == generation, let task {
            guard replayOffset < pendingAudio.count else { return }
            let audio = Data(pendingAudio.dropFirst(replayOffset))
            replayOffset = pendingAudio.count
            do {
                try await task.send(audio)
                log.info("assemblyai replayed \(audio.count) bytes of pending audio after reconnect")
            } catch {
                log.error("assemblyai replay failed: \(error.localizedDescription, privacy: .public)")
                return
            }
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
            await parseAndEmit(json: text)
        case .data(let data):
            if let s = String(data: data, encoding: .utf8) {
                await parseAndEmit(json: s)
            }
        }
    }

    // MARK: - JSON → Caption

    private struct AAIMessage: Decodable {
        let type: String?
        let transcript: String?
        let end_of_turn: Bool?
        let turn_order: Int?
        /// Present when the server formats turns. A turn is complete on
        /// the message where end_of_turn AND turn_is_formatted are both
        /// true; an end_of_turn with turn_is_formatted=false is followed
        /// by a same-turn_order re-send carrying the formatted text.
        let turn_is_formatted: Bool?
        let error: String?
    }

    private func parseAndEmit(json: String) async {
        guard let data = json.data(using: .utf8) else { return }
        let decoded: AAIMessage
        do {
            decoded = try JSONDecoder().decode(AAIMessage.self, from: data)
        } catch {
            return
        }

        // Server-side error frame. Surface the message immediately
        // instead of letting it hide behind "Waiting for audio".
        if decoded.type == "Error", let err = decoded.error, !err.isEmpty {
            log.error("assemblyai server error: \(err, privacy: .public)")
            loadState = .failed("AssemblyAI server error: \(err)")
            connState = .closed
            if let t = task { t.cancel(closeCode: .abnormalClosure, reason: nil) }
            task = nil
            captionContinuation.finish()
            return
        }

        guard decoded.type == "Turn" else { return }

        // --- Turn identity ---
        // Mint a fresh caption id only when the turn actually advances.
        // This keeps the formatted re-send of turn N (same turn_order,
        // supersedes semantics) updating the caption it belongs to,
        // instead of opening a duplicate bubble below the first one.
        let endOfTurn = decoded.end_of_turn ?? false
        let turnOrder = decoded.turn_order
        if let turnOrder {
            if let current = currentTurnOrder, turnOrder < current {
                // Stale re-send for a turn we've already moved past.
                // The ordering guarantee says this shouldn't happen, but
                // honouring it would resurrect already-final text.
                log.info("assemblyai stale turn (order \(turnOrder) < current \(current)); dropping")
                return
            }
            if turnOrder != currentTurnOrder {
                currentTurnOrder = turnOrder
                currentCaptionId = nil
                phraseStartedAt = nil
            }
        }

        // Server has finalised the turn's audio — drop tail buffer so the
        // next reconnect doesn't replay already-transcribed audio. This
        // must happen BEFORE the empty-transcript guard below: a final
        // turn with no text is exactly the "speaker went silent" case.
        // The trigger is end_of_turn alone, not the combined isFinal: the
        // formatted re-send carries no new audio.
        if endOfTurn {
            pendingAudio.removeAll(keepingCapacity: true)
            replayOffset = 0
        }

        // A turn is complete only on the message where end_of_turn AND
        // turn_is_formatted are both true. Older servers don't send
        // turn_is_formatted / turn_order at all — `?? true` and the nil
        // branch keep them on the legacy end_of_turn-is-final behaviour.
        let isFinal: Bool
        if turnOrder != nil {
            isFinal = endOfTurn && (decoded.turn_is_formatted ?? true)
        } else {
            isFinal = endOfTurn
        }

        let text = (decoded.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // Universal-Streaming is English-only; filter against the user's
        // selection anyway so a selection of {de, zh} with .en implicitly
        // included still routes correctly through `accepts(_:)`.
        let detected: Language = .en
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
            updatedAt: Date()
        )
        captionContinuation.yield(caption)

        if isFinal, turnOrder == nil {
            // Legacy servers without turn_order: the final itself is the
            // only signal that the next Turn message starts a new bubble.
            // With turn_order, the advance check above does this instead —
            // resetting here would make the formatted re-send of the same
            // turn open a DUPLICATE bubble.
            currentCaptionId = nil
            phraseStartedAt = nil
        }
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
            if connState == .connected, g == generation {
                triggerReconnect(reason: "heartbeat timeout")
            }
        }
    }

    // MARK: - Helpers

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
