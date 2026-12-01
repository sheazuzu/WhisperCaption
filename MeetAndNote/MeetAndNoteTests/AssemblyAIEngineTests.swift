import Foundation
import Testing
@testable import MeetAndNote

/// Behaviour tests for `AssemblyAIEngine`'s turn handling. The engine
/// talks only to `WebSocketFactory`, mocked here so nothing touches the
/// network.
///
/// The v3 protocol keys turns by `turn_order` and guarantees all
/// messages of a turn arrive before the next turn's first message. A
/// turn is complete only on the message where `end_of_turn` AND
/// `turn_is_formatted` are both true — an unformatted final is followed
/// by a same-`turn_order` re-send carrying the formatted transcript,
/// which SUPERSEDES the earlier message (render the latest transcript,
/// never append). These tests pin that contract onto the caption stream.
@MainActor
@Suite("AssemblyAIEngine")
struct AssemblyAIEngineTests {

    private func makeEngine(
        factory: MockWebSocketFactory,
        settings: LanguageSettings,
        vocabularyHint: String = "",
        apiKey: String = "k",
        heartbeatInterval: TimeInterval = 20,
        heartbeatPongTimeout: TimeInterval = 10
    ) -> AssemblyAIEngine {
        AssemblyAIEngine(
            source: .system,
            apiKey: apiKey,
            vocabularyHint: vocabularyHint,
            settings: settings,
            webSocketFactory: factory,
            heartbeatInterval: heartbeatInterval,
            heartbeatPongTimeout: heartbeatPongTimeout
        )
    }

    /// Wait until `condition` returns true, or fail after `timeout`.
    @discardableResult
    private func waitFor(
        timeout: TimeInterval = 5.0,
        _ description: String = "condition",
        _ condition: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    /// Continuously collects captions off the engine's stream so tests
    /// can assert on arrival (and on NON-arrival, via counts).
    private final class CaptionBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Caption] = []
        var count: Int { lock.withLock { items.count } }
        subscript(index: Int) -> Caption? {
            lock.withLock { items.indices.contains(index) ? items[index] : nil }
        }
        func append(_ caption: Caption) {
            lock.withLock { items.append(caption) }
        }
    }

    private func startCollector(for engine: AssemblyAIEngine) -> (box: CaptionBox, task: Task<Void, Never>) {
        let box = CaptionBox()
        let task = Task {
            for await caption in engine.captions {
                box.append(caption)
            }
        }
        return (box, task)
    }

    private func turnMessage(
        transcript: String,
        endOfTurn: Bool,
        formatted: Bool?,
        order: Int?
    ) -> String {
        var parts: [String] = [
            "\"type\":\"Turn\"",
            "\"transcript\":\"\(transcript)\"",
            "\"end_of_turn\":\(endOfTurn)",
        ]
        if let formatted {
            parts.append("\"turn_is_formatted\":\(formatted)")
        }
        if let order {
            parts.append("\"turn_order\":\(order)")
        }
        return "{" + parts.joined(separator: ",") + "}"
    }

    // MARK: - Formatted re-send

    @Test("formatted re-send of the same turn updates in place instead of duplicating")
    func formattedResendDoesNotDuplicate() async throws {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let transport = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings)

        await engine.prepare()
        #expect(await engine.loadStateSnapshot() == .ready)

        let (box, collector) = startCollector(for: engine)

        // Unformatted final: end_of_turn=true, turn_is_formatted=false.
        transport.enqueueReceiveText(turnMessage(
            transcript: "hello how are you",
            endOfTurn: true,
            formatted: false,
            order: 0
        ))
        // The follow-up formatted message for the SAME turn supersedes it.
        transport.enqueueReceiveText(turnMessage(
            transcript: "Hello, how are you?",
            endOfTurn: true,
            formatted: true,
            order: 0
        ))

        let arrived = await waitFor("two captions") { box.count >= 2 }
        #expect(arrived)
        #expect(box.count == 2, "formatted re-send duplicated the utterance (got \(box.count) captions)")

        let first = try #require(box[0])
        let second = try #require(box[1])
        // The turn is not complete until the formatted message lands.
        #expect(first.isFinal == false)
        #expect(first.text == "hello how are you")
        #expect(second.isFinal == true)
        #expect(second.text == "Hello, how are you?")
        // Same turn → same caption identity, so the re-send replaces the
        // interim in place rather than opening a bubble below it.
        #expect(second.id == first.id)

        collector.cancel()
        await engine.close()
    }

    @Test("turn_order advancing mints a fresh caption id and start time")
    func newTurnMintsNewCaption() async throws {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let transport = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings)

        await engine.prepare()

        let (box, collector) = startCollector(for: engine)

        transport.enqueueReceiveText(turnMessage(
            transcript: "first turn done",
            endOfTurn: true,
            formatted: true,
            order: 0
        ))
        transport.enqueueReceiveText(turnMessage(
            transcript: "second turn starting",
            endOfTurn: false,
            formatted: false,
            order: 1
        ))

        let arrived = await waitFor("two captions") { box.count >= 2 }
        #expect(arrived)

        let first = try #require(box[0])
        let second = try #require(box[1])
        #expect(first.isFinal == true)
        #expect(second.isFinal == false)
        #expect(second.id != first.id, "new turn reused the previous turn's caption id")
        #expect((second.startedAt ?? first.startedAt) >= (first.startedAt ?? .distantPast))

        collector.cancel()
        await engine.close()
    }

    @Test("a stale turn_order below the newest seen is dropped")
    func staleTurnIsDropped() async throws {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let transport = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings)

        await engine.prepare()

        let (box, collector) = startCollector(for: engine)

        transport.enqueueReceiveText(turnMessage(
            transcript: "first turn done",
            endOfTurn: true,
            formatted: true,
            order: 0
        ))
        transport.enqueueReceiveText(turnMessage(
            transcript: "second turn starting",
            endOfTurn: false,
            formatted: false,
            order: 1
        ))
        let arrived = await waitFor("two captions") { box.count >= 2 }
        #expect(arrived)

        // A late re-send for turn 0 (protocol says this shouldn't happen,
        // but if it does, honouring it would resurrect final text).
        transport.enqueueReceiveText(turnMessage(
            transcript: "first turn done",
            endOfTurn: true,
            formatted: true,
            order: 0
        ))

        try? await Task.sleep(nanoseconds: 400_000_000)
        #expect(box.count == 2, "stale turn was emitted (got \(box.count) captions)")

        collector.cancel()
        await engine.close()
    }

    @Test("reconnect resets the turn counter so a fresh session's low turn_orders are accepted")
    func reconnectResetsTurnCounter() async throws {
        // A new socket is a new server-side session: turn_order restarts
        // from 0. If the engine kept the old session's counter, every
        // replayed-audio turn below it would look "stale" and be dropped.
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let transport1 = factory.enqueueNew()
        let transport2Box = TransportBox()
        factory.setAutoBuildSetup { transport2Box.set($0) }
        factory.autoBuild = true
        let engine = makeEngine(factory: factory, settings: settings)

        await engine.prepare()

        let (box, collector) = startCollector(for: engine)

        // Session 1 reaches turn_order 3.
        transport1.enqueueReceiveText(turnMessage(
            transcript: "turn three of the first session",
            endOfTurn: true,
            formatted: true,
            order: 3
        ))
        let arrived = await waitFor("one caption") { box.count >= 1 }
        #expect(arrived)

        // Socket drops; the engine reconnects through the factory.
        transport1.enqueueReceiveError(TestError("dropped"))
        let reconnected = await waitFor("transport 2 opens") { @Sendable in
            factory.openCount >= 2
        }
        #expect(reconnected)
        // Give the engine a beat to finish wiring transport 2 + replay.
        try? await Task.sleep(nanoseconds: 200_000_000)

        // Fresh session's turn 0 must be accepted, not mistaken for a
        // stale turn below the previous session's 3.
        let transport2 = try #require(transport2Box.get())
        transport2.enqueueReceiveText(turnMessage(
            transcript: "turn zero of the second session",
            endOfTurn: true,
            formatted: true,
            order: 0
        ))
        let second = await waitFor("caption after reconnect") { box.count >= 2 }
        #expect(second, "fresh session's turn 0 was dropped as stale")

        collector.cancel()
        await engine.close()
    }

    @Test("legacy servers without turn_order stay on end_of_turn-is-final semantics")
    func legacyTurnWithoutOrderFinalizesImmediately() async throws {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let transport = factory.enqueueNew()
        let engine = makeEngine(factory: factory, settings: settings)

        await engine.prepare()

        let (box, collector) = startCollector(for: engine)

        // No turn_order, no turn_is_formatted — the pre-formatting wire
        // format. end_of_turn alone must finalize.
        transport.enqueueReceiveText(turnMessage(
            transcript: "legacy final",
            endOfTurn: true,
            formatted: nil,
            order: nil
        ))

        let arrived = await waitFor("one caption") { box.count >= 1 }
        #expect(arrived)
        let caption = try #require(box[0])
        #expect(caption.isFinal == true)
        #expect(caption.text == "legacy final")

        collector.cancel()
        await engine.close()
    }

    // MARK: - Query parameters

    @Test("vocabulary hint is sent as v3 keyterms_prompt (JSON array), not v2 word_boost")
    func keytermsPromptInParameter() async throws {
        let settings = LanguageSettings()
        let factory = MockWebSocketFactory()
        let longTerm = String(repeating: "a", count: 80)  // over the 50-char per-term cap → dropped
        let engine = makeEngine(
            factory: factory,
            settings: settings,
            vocabularyHint: "WhisperKit, Core ML, \(longTerm)"
        )

        await engine.prepare()
        #expect(await engine.loadStateSnapshot() == .ready)

        let url = try #require(factory.openHistory.first?.url)
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)

        let keyterms = try #require(items.first { $0.name == "keyterms_prompt" }?.value)
        let decoded = try JSONDecoder().decode([String].self, from: Data(keyterms.utf8))
        #expect(decoded == ["WhisperKit", "Core ML"])

        #expect(items.contains { $0.name == "word_boost" } == false,
                "word_boost is a v2 parameter v3 silently ignores")

        await engine.close()
    }
}
