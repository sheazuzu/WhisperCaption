import Foundation
import Testing
@testable import MeetAndNote

@MainActor
@Suite("SonioxEngine reconnect", .timeLimit(.minutes(1)))
struct SonioxEngineTests {
    private func makeEngine(factory: WebSocketFactory, settings: LanguageSettings,
                            heartbeatInterval: TimeInterval = 60, diarize: Bool = false) -> SonioxEngine {
        SonioxEngine(source: .system, apiKey: "test-key", diarize: diarize, settings: settings,
                     webSocketFactory: factory, heartbeatInterval: heartbeatInterval,
                     heartbeatPongTimeout: 0.05)
    }

    private func waitFor(timeout: TimeInterval = 5,
                         _ condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test("recoverable server errors reconnect automatically", arguments: [
        "{\"error_code\":408,\"error_type\":\"request_timeout\",\"error_message\":\"Request timeout.\"}",
        "{\"error_code\":408,\"error_message\":\"Audio data decode timeout\"}",
        "{\"error_code\":413,\"error_type\":\"max_duration_reached\"}",
        "{\"error_code\":429,\"error_type\":\"limit_exceeded\"}",
        "{\"error_code\":500,\"error_type\":\"internal_error\"}",
        "{\"error_code\":503,\"error_type\":\"service_unavailable\"}"
    ])
    func recoverableErrorsReconnect(frame: String) async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let first = factory.enqueueNew()
        let second = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings)
        await engine.prepare()
        first.enqueueReceiveText(frame)
        #expect(await waitFor { !second.sentFrames.isEmpty })
        #expect(await engine.loadStateSnapshot() == .ready)
        #expect(first.cancelled)
        #expect(factory.openCount == 2)
        await engine.close()
    }

    @Test("timeout preserves the caption stream and replays audio without duplicated text")
    func timeoutReplaysAndContinuesCaptions() async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let first = factory.enqueueNew()
        let second = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings)
        var captions: [Caption] = []
        var finished = false
        let collector = Task { @MainActor in
            for await caption in engine.captions { captions.append(caption) }
            finished = true
        }
        await engine.prepare()
        await engine.ingest(Array(repeating: 0.1, count: 1000))
        first.enqueueReceiveText("{\"tokens\":[{\"text\":\"Hello\",\"is_final\":true}]}")
        #expect(await waitFor { captions.count == 1 })
        first.enqueueReceiveText("{\"error_code\":408,\"error_message\":\"Input too slow\"}")
        #expect(await waitFor { first.cancelled })
        await engine.ingest(Array(repeating: 0.2, count: 500))
        #expect(await waitFor { second.sentDataByteCount == 3000 })
        #expect(!finished)
        #expect(await engine.loadStateSnapshot() == .ready)
        #expect(second.sentFrames.first == first.sentFrames.first)
        second.enqueueReceiveText("{\"tokens\":[{\"text\":\"Hello world\",\"is_final\":true},{\"text\":\"<end>\",\"is_final\":true}]}")
        #expect(await waitFor { captions.count == 2 })
        #expect(captions.last?.text == "Hello world")
        #expect(captions.last?.id == captions.first?.id)
        #expect(captions.last?.isFinal == true)
        await engine.close()
        await collector.value
        #expect(finished)
    }

    @Test("authentication, billing, configuration and unknown errors remain fatal", arguments: [400, 401, 402, 403, 499])
    func fatalErrorsDoNotReconnect(code: Int) async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        factory.autoBuild = true
        let first = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings)
        await engine.prepare()
        first.enqueueReceiveText("{\"error_code\":\(code),\"error_message\":\"Rejected\"}")
        #expect(await waitFor {
            if case .failed = await engine.loadStateSnapshot() { return true }
            return false
        })
        try? await Task.sleep(for: .milliseconds(750))
        #expect(factory.openCount == 1)
        await engine.close()
    }

    @Test("an error queued during startup is handled after connection activation")
    func immediateTimeoutReconnects() async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let first = factory.enqueueNew()
        let second = factory.enqueueNew()
        first.enqueueReceiveText("{\"error_code\":408}")
        let engine = makeEngine(factory: factory, settings: settings)
        await engine.prepare()
        #expect(await waitFor { !second.sentFrames.isEmpty })
        #expect(await engine.loadStateSnapshot() == .ready)
        await engine.close()
    }

    @Test("transport timeout retries even after repeated short connections")
    func repeatedTimeoutsRemainRecoverable() async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let transports = (0..<4).map { _ in factory.enqueueNew() }
        for transport in transports.prefix(3) {
            transport.enqueueReceiveError(URLError(.timedOut))
        }
        let engine = makeEngine(factory: factory, settings: settings)
        await engine.prepare()
        #expect(await waitFor(timeout: 8) { !transports[3].sentFrames.isEmpty })
        #expect(await engine.loadStateSnapshot() == .ready)
        #expect(transports.prefix(3).allSatisfy { $0.cancelled })
        await engine.close()
    }

    @Test("idle audio sends Soniox application keepalive, not just PING")
    func idleKeepalive() async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let first = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings, heartbeatInterval: 0.05)
        await engine.prepare()
        #expect(await waitFor { first.sentFrames.contains(.text("{\"type\":\"keepalive\"}")) })
        #expect(await waitFor { first.pingCount > 0 })
        #expect(first.sentDataByteCount == 0)
        #expect(factory.openCount == 1)
        await engine.close()
    }

    @Test("keepalive send failure reconnects")
    func keepaliveFailureReconnects() async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let first = factory.enqueueNew()
        let second = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings, heartbeatInterval: 0.05)
        await engine.prepare()
        first.setSendError(URLError(.timedOut))
        #expect(await waitFor { !second.sentFrames.isEmpty })
        #expect(await engine.loadStateSnapshot() == .ready)
        await engine.close()
    }

    @Test("a hung keepalive cannot prevent the watchdog from reconnecting")
    func hungKeepaliveReconnects() async {
        let settings = LanguageSettings()
        let gate = SonioxSendGate()
        let first = SonioxHookTransport { isAudio in
            if !isAudio { await gate.waitAfterFirstCall() }
        }
        let second = MockWebSocketTransport()
        let factory = SonioxSequenceFactory([first, second])
        let engine = makeEngine(factory: factory, settings: settings, heartbeatInterval: 0.05)
        await engine.prepare()
        #expect(await waitFor { await gate.waiting })
        #expect(await waitFor { !second.sentFrames.isEmpty })
        #expect(first.base.cancelled)
        #expect(await engine.loadStateSnapshot() == .ready)
        await gate.release()
        await engine.close()
    }

    @Test("stop during backoff prevents subsequent reconnects")
    func closeDuringBackoff() async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        factory.autoBuild = true
        let first = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings)
        await engine.prepare()
        first.enqueueReceiveText("{\"error_code\":408}")
        #expect(await waitFor { first.cancelled })
        await engine.close()
        try? await Task.sleep(for: .milliseconds(750))
        #expect(factory.openCount == 1)
    }

    @Test("stopping during config or replay cannot resurrect the connection", arguments: [false, true])
    func closeDuringConnection(replaying: Bool) async {
        let settings = LanguageSettings()
        let first = MockWebSocketTransport()
        let gate = SonioxSendGate()
        let blocked = SonioxHookTransport { isAudio in
            if isAudio == replaying { await gate.wait() }
        }
        let factory = SonioxSequenceFactory(replaying ? [first, blocked] : [blocked])
        let engine = makeEngine(factory: factory, settings: settings)
        let prepareTask = Task { await engine.prepare() }
        if replaying {
            await prepareTask.value
            await engine.ingest([0.1, 0.2])
            first.enqueueReceiveText("{\"error_code\":408}")
        }
        #expect(await waitFor { await gate.waiting })
        await engine.close()
        await gate.release()
        await prepareTask.value
        try? await Task.sleep(for: .milliseconds(750))
        #expect(blocked.base.cancelled)
        #expect(blocked.base.pingCount == 0)
        #expect(factory.openCount == (replaying ? 2 : 1))
    }

    @Test("audio arriving during replay survives resets", arguments: [false, true])
    func audioDuringReplayIsNotLost(reset: Bool) async {
        let settings = LanguageSettings()
        let first = MockWebSocketTransport()
        let gate = SonioxSendGate()
        let second = SonioxHookTransport { isAudio in
            if isAudio { await gate.wait() }
        }
        let factory = SonioxSequenceFactory([first, second])
        let engine = makeEngine(factory: factory, settings: settings)
        await engine.prepare()
        await engine.ingest([0.1, 0.2])
        first.enqueueReceiveText("{\"error_code\":408}")
        #expect(await waitFor { await gate.waiting })
        if reset { await engine.reset() }
        await engine.ingest([0.3])
        await gate.release()
        #expect(await waitFor { second.base.sentDataByteCount == 6 })
        #expect(await engine.loadStateSnapshot() == .ready)
        await engine.close()
    }

    @Test("failed replay closes the failed socket and retries the same audio")
    func replayFailureRetries() async {
        let settings = LanguageSettings()
        let first = MockWebSocketTransport()
        let second = SonioxHookTransport { isAudio in
            if isAudio { throw URLError(.timedOut) }
        }
        let third = MockWebSocketTransport()
        let factory = SonioxSequenceFactory([first, second, third])
        let engine = makeEngine(factory: factory, settings: settings)
        await engine.prepare()
        await engine.ingest([0.1, 0.2])
        first.enqueueReceiveText("{\"error_code\":408}")
        #expect(await waitFor { third.sentDataByteCount == 4 })
        #expect(second.base.cancelled)
        #expect(await engine.loadStateSnapshot() == .ready)
        await engine.close()
    }

    // MARK: - Speaker diarization

    @Test("diarize session config requests enable_speaker_diarization")
    func diarizeConfigSent() async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let first = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings, diarize: true)
        await engine.prepare()
        #expect(await waitFor { !first.sentFrames.isEmpty })
        guard case .text(let config)? = first.sentFrames.first else {
            Issue.record("First frame should be the JSON config text frame, got \(String(describing: first.sentFrames.first))")
            await engine.close()
            return
        }
        #expect(config.contains("\"enable_speaker_diarization\":true"))
        await engine.close()
    }

    @Test("speaker turn commits the old utterance as final and opens a new caption under the new speaker")
    func speakerTurnCommitsAndReopens() async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let first = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings, diarize: true)
        var captions: [Caption] = []
        let collector = Task { @MainActor in
            for await caption in engine.captions { captions.append(caption) }
        }
        await engine.prepare()

        // Soniox labels speakers 1-based; the engine normalizes to 0-based.
        first.enqueueReceiveText("{\"tokens\":[{\"text\":\"Hello from speaker one\",\"is_final\":true,\"speaker\":\"1\"}]}")
        #expect(await waitFor { captions.count == 1 })
        #expect(captions[0].text == "Hello from speaker one")
        #expect(captions[0].speaker == 0)
        #expect(captions[0].isFinal == false)

        // Speaker 2 takes over in the next frame: the old utterance must
        // commit as final under speaker 0, and the new text opens a
        // fresh caption under speaker 1.
        first.enqueueReceiveText("{\"tokens\":[{\"text\":\"and speaker two replies\",\"is_final\":true,\"speaker\":\"2\"}]}")
        #expect(await waitFor { captions.count == 3 })

        let commit = captions[1]
        #expect(commit.text == "Hello from speaker one")
        #expect(commit.isFinal == true)
        #expect(commit.speaker == 0)
        #expect(commit.id == captions[0].id)

        let fresh = captions[2]
        #expect(fresh.text == "and speaker two replies")
        #expect(fresh.isFinal == false)
        #expect(fresh.speaker == 1)
        #expect(fresh.id != commit.id)

        await engine.close()
        await collector.value
    }

    @Test("integer speaker values in tokens are tolerated (defensive decoding)")
    func integerSpeakerTokenDecodes() async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let first = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings, diarize: true)
        var captions: [Caption] = []
        let collector = Task { @MainActor in
            for await caption in engine.captions { captions.append(caption) }
        }
        await engine.prepare()

        // A raw JSON number must not fail the whole frame — it decodes
        // and normalizes like the string form.
        first.enqueueReceiveText("{\"tokens\":[{\"text\":\"numbered speaker\",\"is_final\":true,\"speaker\":3}]}")
        #expect(await waitFor { captions.count == 1 })
        #expect(captions[0].text == "numbered speaker")
        #expect(captions[0].speaker == 2)

        await engine.close()
        await collector.value
    }

    @Test("reconnect emits a streamResumed engine event, initial connect does not")
    func reconnectEmitsStreamResumed() async {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let first = factory.enqueueNew()
        let second = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings)
        var events: [EngineEvent] = []
        let collector = Task { @MainActor in
            for await event in engine.events { events.append(event) }
        }

        await engine.prepare()
        // Initial connect must NOT emit — no diarization state existed
        // before it, so there is nothing to disclaim.
        try? await Task.sleep(for: .milliseconds(150))
        #expect(events.isEmpty)

        first.enqueueReceiveText("{\"error_code\":408,\"error_type\":\"request_timeout\",\"error_message\":\"Request timeout.\"}")
        #expect(await waitFor { !second.sentFrames.isEmpty })
        #expect(await waitFor { events == [.streamResumed] })

        await engine.close()
        await collector.value
    }
}

private actor SonioxSendGate {
    private(set) var waiting = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var calls = 0

    func waitAfterFirstCall() async {
        calls += 1
        if calls > 1 { await wait() }
    }

    func wait() async {
        guard !released else { return }
        waiting = true
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private nonisolated final class SonioxHookTransport: WebSocketTransport, Sendable {
    let base = MockWebSocketTransport()
    let hook: @Sendable (Bool) async throws -> Void

    init(hook: @escaping @Sendable (Bool) async throws -> Void) { self.hook = hook }

    func send(_ data: Data) async throws {
        try await hook(true)
        try await base.send(data)
    }

    func send(_ text: String) async throws {
        if !text.isEmpty { try await hook(false) }
        try await base.send(text)
    }

    func receive() async throws -> WebSocketTransportMessage { try await base.receive() }
    func sendPing() async -> Error? { await base.sendPing() }
    func cancel(closeCode: WebSocketTransportCloseCode, reason: Data?) {
        base.cancel(closeCode: closeCode, reason: reason)
    }
}

private nonisolated final class SonioxSequenceFactory: WebSocketFactory, @unchecked Sendable {
    private let lock = NSLock()
    private let transports: [WebSocketTransport]
    private var count = 0
    var openCount: Int { lock.withLock { count } }

    init(_ transports: [WebSocketTransport]) { self.transports = transports }

    func open(url: URL, protocols: [String]) -> WebSocketTransport {
        lock.withLock {
            let index = count
            count += 1
            if index < transports.count { return transports[index] }
            let unexpected = MockWebSocketTransport()
            unexpected.setSendError(URLError(.cannotConnectToHost))
            return unexpected
        }
    }
}
