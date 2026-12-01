import Foundation
import Testing
@testable import MeetAndNote

/// Behaviour tests for `BubbleSplitter`. The splitter is an aggregator: it
/// keeps a "live" bubble open across streaming partials, only emitting a
/// `isFinal=true` head when accumulated text crosses `maxChars`. These tests
/// pin that contract down — anything outside of it (silence-driven finals,
/// engine id rollover) is the responsibility of `CaptionStream`.
@MainActor
@Suite("BubbleSplitter")
struct BubbleSplitterTests {

    private let baseDate = Date(timeIntervalSinceReferenceDate: 0)

    // MARK: - Empty / short input

    @Test("process() on whitespace-only text returns no captions")
    func emptyTextReturnsNoCaptions() {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 80, sentenceAware: true)
        let input = Caption(
            id: UUID(),
            source: .microphone,
            text: "   ",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )

        let out = splitter.process(input, config: config)
        #expect(out.isEmpty)
    }

    @Test("Short final caption is passed through as a single non-final bubble")
    func shortFinalPassesThrough() {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 80, sentenceAware: true)
        let input = Caption(
            id: UUID(),
            source: .microphone,
            text: "hello there",
            isFinal: true,
            startedAt: baseDate,
            updatedAt: baseDate
        )

        let out = splitter.process(input, config: config)
        #expect(out.count == 1)
        let bubble = out.first
        #expect(bubble?.text == "hello there")
        // Aggregator behaviour: engine "final" is downgraded to live so the
        // bubble can keep growing.
        #expect(bubble?.isFinal == false)
    }

    // MARK: - Splitting

    @Test("A single emit several caps long splits repeatedly until the tail fits")
    func oversizedEmitSplitsRepeatedly() throws {
        // Cloud engines can commit 200-400 chars in one final (VAD-based
        // commits, diarization turn breaks). One cut per emit left the
        // tail still over the cap until the NEXT emit — or forever when
        // the final was the utterance's last. The splitter must loop.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 30, sentenceAware: true)
        let engineID = UUID()

        let input = Caption(
            id: engineID,
            source: .system,
            text: "Sentence one here. Sentence two here. Sentence three here.",
            isFinal: true,
            startedAt: baseDate,
            updatedAt: baseDate
        )

        let out = splitter.process(input, config: config)
        #expect(out.count == 3)
        #expect(out[0].isFinal)
        #expect(out[0].text == "Sentence one here.")
        #expect(out[1].isFinal)
        #expect(out[1].text == "Sentence two here.")
        #expect(!out[2].isFinal)
        #expect(out[2].text == "Sentence three here.")
        #expect(out[2].text.count <= 30, "tail still over the cap")
        #expect(out[0].id != out[1].id)
        #expect(out[1].id != out[2].id)

        // Follow-up partial for the same engine utterance: everything up
        // to the live tail was already shipped, so the live bubble only
        // grows by the new words — no re-shipped heads, no duplicates.
        let followUp = Caption(
            id: engineID,
            source: .system,
            text: "Sentence one here. Sentence two here. Sentence three here. And more",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(0.5)
        )
        let out2 = splitter.process(followUp, config: config)
        #expect(out2.count == 1)
        #expect(out2.first?.id == out[2].id, "live tail must keep its own id")
        #expect(out2.first?.text == "Sentence three here. And more")
    }

    @Test("Abbreviation dots are not sentence boundaries")
    func abbreviationDotsDoNotSplit() throws {
        // The period in "Dr." sits inside the sentence window; treating
        // it as a boundary cut the name across bubbles ("Thanks Dr." |
        // "Smith for…"). The first cut must land after the name, at a
        // word boundary instead — and the multi-cut loop trims the
        // remaining 51-char tail to cap-sized chunks.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 20, sentenceAware: true)
        let input = Caption(
            id: UUID(),
            source: .microphone,
            text: "Thanks Dr. Smith for joining us today everyone else is also here now",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )

        let out = splitter.process(input, config: config)
        #expect(out.count == 4)
        let head = try #require(out.first)
        #expect(head.text.hasPrefix("Thanks Dr."))
        #expect(head.text.hasSuffix("Smith"),
                "cut landed inside the name: '\(head.text)'")
        // Every chunk but the last is final; the tail fits the cap.
        #expect(out.dropLast().allSatisfy { $0.isFinal })
        #expect(out.last?.isFinal == false)
        #expect(out.allSatisfy { $0.text.count <= 20 },
                "a chunk exceeded maxChars: \(out.map(\.text))")
    }

    @Test("A full stop at ~45% of the cap beats a comma later in the narrow zone")
    func wideSentenceWindowPreferredOverLaterComma() throws {
        // The full stop sits at index 25 of a 60-char cap (~42%) — inside
        // the wide (~60%) sentence window but OUTSIDE the old ~30% zone.
        // The comma at index 44 is inside the narrow fallback zone. With
        // both tiers on the narrow zone the splitter never saw the full
        // stop and cut mid-sentence at the comma.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 60, sentenceAware: true)
        let input = Caption(
            id: UUID(),
            source: .microphone,
            text: "Alpha bravo charlie delta. Echo foxtrot golf, hotel india juliet kilo lima",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )

        let out = splitter.process(input, config: config)
        #expect(out.count == 2)
        let head = try #require(out.first)
        #expect(head.text == "Alpha bravo charlie delta.")
        #expect(out.last?.text.hasPrefix("Echo foxtrot golf") == true)
    }

    @Test("Closing quotes after a sentence terminator stay with the head")
    func closingQuoteRidesWithHead() throws {
        // The terminator is followed by a closing quote; the cut must
        // land AFTER the quote so the tail doesn't open with an orphan
        // `"` and the head isn't left dangling mid-quotation.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 30, sentenceAware: true)
        let input = Caption(
            id: UUID(),
            source: .microphone,
            text: "She said \"stop.\" then left the room quietly",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )

        let out = splitter.process(input, config: config)
        #expect(out.count == 2)
        #expect(out.first?.text == "She said \"stop.\"")
        #expect(out.last?.text == "then left the room quietly")
    }

    @Test("Long input splits at the sentence boundary when sentence-aware is on")
    func longInputSplitsAtSentenceBoundary() throws {
        let splitter = BubbleSplitter()
        // maxChars=20, safeFloor=14. The period after "First sentence" lives
        // at index 14, which sits at the bottom of the safe zone — exactly
        // where the splitter is supposed to cut.
        let config = BubbleSplitter.Config(maxChars: 20, sentenceAware: true)
        let input = Caption(
            id: UUID(),
            source: .microphone,
            text: "First sentence. Second sentence here",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )

        let out = splitter.process(input, config: config)
        #expect(out.count == 2)

        let head = try #require(out.first)
        let tail = try #require(out.last)
        #expect(head.isFinal)
        #expect(head.text.hasSuffix("sentence."))
        #expect(!tail.isFinal)
        #expect(tail.text.contains("Second sentence"))
        // Head and tail wear different ids — the head closes out the old
        // bubble, the tail opens a fresh one.
        #expect(head.id != tail.id)
    }

    @Test("Long Chinese input splits after 。 instead of hard-cutting mid-word")
    func chineseInputSplitsAtSentenceTerminator() throws {
        let splitter = BubbleSplitter()
        // maxChars=10, safeFloor=7. The 。 after 开始了 lives at index 7 —
        // inside the safe zone. Before CJK terminators were recognised the
        // search missed it, the whitespace fallback found nothing, and the
        // splitter cut at index 10, mid-word.
        let config = BubbleSplitter.Config(maxChars: 10, sentenceAware: true)
        let input = Caption(
            id: UUID(),
            source: .microphone,
            text: "第一部分开始了。接下来继续",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )

        let out = splitter.process(input, config: config)
        #expect(out.count == 2)

        let head = try #require(out.first)
        let tail = try #require(out.last)
        #expect(head.isFinal)
        #expect(head.text == "第一部分开始了。")
        #expect(!tail.isFinal)
        #expect(tail.text == "接下来继续")
    }

    @Test("Chinese input without a sentence terminator in range falls back to a clause separator")
    func chineseInputFallsBackToClauseSeparator() throws {
        // maxChars=8, fallbackFloor=5. No 。 anywhere; the ，at index 6 is
        // the best available boundary. (The tail is kept short so the
        // multi-cut loop doesn't fire here — it has its own test.)
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 8, sentenceAware: true)
        let input = Caption(
            id: UUID(),
            source: .microphone,
            text: "先说一下背景，这里仔细听",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )

        let out = splitter.process(input, config: config)
        #expect(out.count == 2)

        let head = try #require(out.first)
        let tail = try #require(out.last)
        #expect(head.isFinal)
        #expect(head.text == "先说一下背景，")
        #expect(tail.text == "这里仔细听")
    }

    // MARK: - Stable id across partials

    @Test("Repeated partials for the same engine id keep the same live bubble id")
    func samePartialIdKeepsLiveBubbleId() {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 200, sentenceAware: true)
        let engineID = UUID()

        let first = Caption(
            id: engineID,
            source: .microphone,
            text: "hello",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        let second = Caption(
            id: engineID,
            source: .microphone,
            text: "hello world",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(0.5)
        )

        let outA = splitter.process(first, config: config)
        let outB = splitter.process(second, config: config)
        #expect(outA.count == 1)
        #expect(outB.count == 1)
        #expect(outA.first?.id == outB.first?.id)
        #expect(outB.first?.text == "hello world")
    }

    @Test("Whisper rewriting text before a split point doesn't corrupt the tail")
    func rewrittenPrefixResyncs() throws {
        // Whisper re-decodes the whole phrase on every interim update, so
        // text BEFORE the offset we already shipped can change ("First
        // sentence." → "The first sentence."). A raw character offset
        // then points into the middle of a word and the tail shows
        // garbage ("ce. Second sentence here"). The splitter must
        // re-anchor the offset against the rewritten text.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 20, sentenceAware: true)
        let engineID = UUID()

        // Interim 1: long enough to split at the sentence boundary.
        let first = Caption(
            id: engineID,
            source: .microphone,
            text: "First sentence. Second sentence here",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        let outA = splitter.process(first, config: config)
        #expect(outA.count == 2)
        let tailID = try #require(outA.last).id
        #expect(outA.last?.text == "Second sentence here")

        // Interim 2: same phrase, same engine id, but the text before the
        // shipped span grew by four characters.
        let second = Caption(
            id: engineID,
            source: .microphone,
            text: "The first sentence. Second sentence here",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(0.5)
        )
        let outB = splitter.process(second, config: config)

        #expect(outB.count == 1)
        let live = try #require(outB.first)
        #expect(live.id == tailID, "Tail bubble should keep growing under its own id")
        #expect(live.text == "Second sentence here",
                "Tail corrupted by rewritten prefix: '\(live.text)'")
    }

    @Test("liveBubble(for:) flags a bubble whose engine final ended a sentence")
    func sentenceCompleteFlagOnEngineFinal() {
        // CaptionStream's silence task reads this flag to apply a shorter
        // close window: the engine finished its utterance AND the text
        // ends on a terminator, so there is nothing left to append.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 200, sentenceAware: true)
        let engineID = UUID()

        let partial = Caption(
            id: engineID,
            source: .microphone,
            text: "this is a sentence",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        _ = splitter.process(partial, config: config)
        #expect(splitter.liveBubble(for: .microphone)?.sentenceComplete == false,
                "Interim text without a terminator must not flag the bubble")

        let final = Caption(
            id: engineID,
            source: .microphone,
            text: "this is a sentence.",
            isFinal: true,
            startedAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(0.5)
        )
        _ = splitter.process(final, config: config)
        #expect(splitter.liveBubble(for: .microphone)?.sentenceComplete == true,
                "Engine final ending on a terminator should flag the bubble")
    }

    // MARK: - liveBubble / forgetLive / resetAll

    @Test("A final ending on an abbreviation ('…with Mr.') is not sentence-complete")
    func finalEndingOnAbbreviationIsNotSentenceComplete() {
        // The silence task shortens its close window when the engine's
        // final ends a sentence. "let me introduce Mr." ends on an
        // abbreviation dot, not a sentence — cutting there would split
        // the introduction mid-name. It must NOT count as complete.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 200, sentenceAware: true)
        let engineID = UUID()

        let abbrev = Caption(
            id: engineID,
            source: .microphone,
            text: "let me introduce Mr.",
            isFinal: true,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        _ = splitter.process(abbrev, config: config)
        #expect(splitter.liveBubble(for: .microphone)?.sentenceComplete == false,
                "'Mr.' is an abbreviation, not a sentence end")

        let complete = Caption(
            id: engineID,
            source: .microphone,
            text: "let me introduce Mr. Smith.",
            isFinal: true,
            startedAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(0.5)
        )
        _ = splitter.process(complete, config: config)
        #expect(splitter.liveBubble(for: .microphone)?.sentenceComplete == true,
                "the completed sentence should flag the bubble")
    }

    @Test("liveBubble(for:) reports the live bubble until it's forgotten")
    func liveBubbleReportsCurrentBubble() {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 200, sentenceAware: true)

        #expect(splitter.liveBubble(for: .microphone) == nil)

        let partial = Caption(
            id: UUID(),
            source: .microphone,
            text: "live text",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        let out = splitter.process(partial, config: config)
        let bubble = splitter.liveBubble(for: .microphone)
        #expect(bubble != nil)
        #expect(bubble?.id == out.first?.id)

        splitter.forgetLive(source: .microphone)
        #expect(splitter.liveBubble(for: .microphone) == nil)
    }

    @Test("finalize(source:) discards already-shipped engine text — next emit shows only NEW content")
    func finalizeDropsConsumedTextOnNextEmit() {
        // After a silence timeout, CaptionStream finalises the live bubble.
        // The engine can resume emitting the same phrase
        // under the same engineId, with caption.text containing everything
        // from the start of the phrase. The splitter must show ONLY the
        // delta past the finalize point — not re-emit the pre-finalize text
        // as a duplicate bubble.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 400, sentenceAware: true)
        let engineID = UUID()

        let before = Caption(
            id: engineID,
            source: .microphone,
            text: "hello world this is the first part",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        let outA = splitter.process(before, config: config)
        let beforeBubbleID = outA.first?.id

        // The stream finalises the bubble after a silence timeout.
        splitter.finalize(source: .microphone)

        // Engine continues to emit for the same phrase: caption.text now
        // contains the old content + new content.
        let after = Caption(
            id: engineID,
            source: .microphone,
            text: "hello world this is the first part and then more",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(1)
        )
        let outB = splitter.process(after, config: config)

        #expect(outB.count == 1)
        let fresh = try? #require(outB.first)
        #expect(fresh?.id != beforeBubbleID, "Splitter reused the closed bubble's id")
        // The new bubble must show ONLY the content past the finalize
        // point — not duplicate the pre-finalize text.
        #expect(fresh?.text.contains("hello world") == false,
                "Pre-finalize content leaked into the new bubble: '\(fresh?.text ?? "")'")
        #expect(fresh?.text.contains("and then more") == true)
    }

    @Test("finalize(source:) gives the next bubble a fresh startedAt at finalize time")
    func finalizeRefreshesBubbleStartedAt() {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 400, sentenceAware: true)
        let engineID = UUID()
        // Engine reports a phrase that started in the distant past.
        let oldPhraseStart = Date(timeIntervalSinceReferenceDate: 0)

        let before = Caption(
            id: engineID,
            source: .microphone,
            text: "early content",
            isFinal: false,
            startedAt: oldPhraseStart,
            updatedAt: oldPhraseStart
        )
        _ = splitter.process(before, config: config)

        let finalizeAt = Date()
        splitter.finalize(source: .microphone)

        let after = Caption(
            id: engineID,
            source: .microphone,
            text: "early content and continuation text",
            isFinal: false,
            startedAt: oldPhraseStart,
            updatedAt: Date()
        )
        let outB = splitter.process(after, config: config)
        let fresh = outB.first

        // The new bubble's startedAt should reflect the finalize moment,
        // NOT the engine's old phrase start.
        #expect(fresh != nil)
        #expect((fresh?.startedAt ?? .distantPast) >= finalizeAt,
                "Bubble startedAt = \(fresh?.startedAt ?? .distantPast), finalizeAt = \(finalizeAt) — expected new bubble to be timestamped at finalize time")
    }

    @Test("forgetLive(source:) starts a fresh bubble even when the next emit reuses the same engine id")
    func forgetLiveThenSameEngineIdStartsFreshBubble() {
        // An engine emits interim updates for one phrase. Forgetting its
        // live bubble must allow a fresh bubble even if subsequent updates
        // reuse the same engineId.
        // The splitter must mint a fresh ourId — otherwise the new emit
        // collides with the already-final prior bubble and overwrites it.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 200, sentenceAware: true)
        let engineID = UUID()

        let first = Caption(
            id: engineID,
            source: .microphone,
            text: "ongoing phrase",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        let outA = splitter.process(first, config: config)
        let firstID = outA.first?.id

        splitter.forgetLive(source: .microphone)

        let second = Caption(
            id: engineID,           // <-- SAME engine id, phrase continues
            source: .microphone,
            text: "ongoing phrase and more",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(0.5)
        )
        let outB = splitter.process(second, config: config)
        let secondID = outB.first?.id

        #expect(firstID != nil)
        #expect(secondID != nil)
        #expect(firstID != secondID, "Splitter reused the engine id as ourId after forgetLive — the new bubble collides with the closed one")
    }

    @Test("forgetLive(source:) starts a fresh bubble on the next emit")
    func forgetLiveStartsFreshBubble() {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 200, sentenceAware: true)

        let firstEngineID = UUID()
        let first = Caption(
            id: firstEngineID,
            source: .microphone,
            text: "first bubble",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        let outA = splitter.process(first, config: config)
        let firstBubbleID = outA.first?.id

        splitter.forgetLive(source: .microphone)

        let second = Caption(
            id: UUID(),
            source: .microphone,
            text: "second bubble",
            isFinal: false,
            startedAt: baseDate.addingTimeInterval(1),
            updatedAt: baseDate.addingTimeInterval(1)
        )
        let outB = splitter.process(second, config: config)
        let secondBubbleID = outB.first?.id

        #expect(firstBubbleID != nil)
        #expect(secondBubbleID != nil)
        #expect(firstBubbleID != secondBubbleID)
    }

    @Test("resetAll() clears both microphone and system state")
    func resetAllClearsBothSources() {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 200, sentenceAware: true)

        let mic = Caption(
            id: UUID(),
            source: .microphone,
            text: "mic line",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        let sys = Caption(
            id: UUID(),
            source: .system,
            text: "system line",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        _ = splitter.process(mic, config: config)
        _ = splitter.process(sys, config: config)
        #expect(splitter.liveBubble(for: .microphone) != nil)
        #expect(splitter.liveBubble(for: .system) != nil)

        splitter.resetAll()
        #expect(splitter.liveBubble(for: .microphone) == nil)
        #expect(splitter.liveBubble(for: .system) == nil)
    }

    // MARK: - Cross-source independence

    @Test("Microphone and system bubbles run in parallel with independent ids")
    func crossSourceIndependence() {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 200, sentenceAware: true)

        let mic = Caption(
            id: UUID(),
            source: .microphone,
            text: "mic line",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        let sys = Caption(
            id: UUID(),
            source: .system,
            text: "system line",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )

        let micOut = splitter.process(mic, config: config)
        let sysOut = splitter.process(sys, config: config)

        #expect(micOut.first?.source == .microphone)
        #expect(sysOut.first?.source == .system)
        #expect(micOut.first?.id != sysOut.first?.id)

        let micLive = splitter.liveBubble(for: .microphone)
        let sysLive = splitter.liveBubble(for: .system)
        #expect(micLive != nil)
        #expect(sysLive != nil)
        #expect(micLive?.id != sysLive?.id)
    }

    @Test("A speaker label flip mid-utterance (same engine id) breaks the bubble")
    func midUtteranceSpeakerFlipBreaksBubble() throws {
        // Engines that diarize can revise a speaker label on a later emit
        // of the SAME utterance (interim unlabelled → final labelled, or a
        // correction). The open bubble is attributed to the old speaker,
        // so the rest of the utterance must move to a fresh bubble under
        // the new speaker — without re-showing what the old bubble already
        // displayed.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 400, sentenceAware: true)
        let engineID = UUID()

        let partial = Caption(id: engineID, source: .system, text: "hello from speaker one", isFinal: false,
                              startedAt: baseDate, updatedAt: baseDate, speaker: 0)
        _ = splitter.process(partial, config: config)

        let flipped = Caption(id: engineID, source: .system,
                              text: "hello from speaker one and speaker two adds this",
                              isFinal: false,
                              startedAt: baseDate, updatedAt: baseDate.addingTimeInterval(1),
                              speaker: 1)
        let out = splitter.process(flipped, config: config)

        #expect(out.count == 2)
        let head = try #require(out.first)
        let tail = try #require(out.last)
        #expect(head.isFinal)
        #expect(head.speaker == 0)
        #expect(head.text == "hello from speaker one")
        #expect(!tail.isFinal)
        #expect(tail.speaker == 1)
        #expect(tail.text == "and speaker two adds this",
                "Old speaker's text leaked into the new speaker's bubble: '\(tail.text)'")
    }

    @Test("A speaker turn opening with over-cap text still respects maxChars")
    func speakerTurnOpeningOverCapStillSplits() throws {
        // The fresh bubble a speaker turn opens is seeded by re-entering
        // process(), so an opening utterance longer than the cap splits
        // exactly like any other emit. Before the re-entry, the opening
        // text was emitted whole and bypassed maxChars entirely.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 20, sentenceAware: true)

        let a = Caption(id: UUID(), source: .system, text: "hello everyone", isFinal: true,
                        startedAt: baseDate, updatedAt: baseDate, speaker: 0)
        _ = splitter.process(a, config: config)

        let b = Caption(id: UUID(), source: .system, text: "First sentence. Second sentence here", isFinal: false,
                        startedAt: baseDate.addingTimeInterval(1), updatedAt: baseDate.addingTimeInterval(1), speaker: 1)
        let out = splitter.process(b, config: config)

        #expect(out.count == 3)
        #expect(out[0].isFinal)
        #expect(out[0].speaker == 0)
        #expect(out[0].text == "hello everyone")
        #expect(out[1].isFinal)
        #expect(out[1].speaker == 1)
        #expect(out[1].text == "First sentence.")
        #expect(!out[2].isFinal)
        #expect(out[2].speaker == 1)
        #expect(out[2].text == "Second sentence here")
    }

    // MARK: - Speaker diarization

    @Test("Speaker label rides along on a normal pass-through bubble")
    func speakerCarriesOnPassThrough() {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 200, sentenceAware: true)
        let engineID = UUID()

        let partial = Caption(
            id: engineID,
            source: .system,
            text: "hello from speaker one",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate,
            speaker: 0
        )
        let out = splitter.process(partial, config: config)

        #expect(out.count == 1)
        #expect(out.first?.speaker == 0)
    }

    @Test("Late speaker attribution (final-only labels) updates the open bubble without breaking it")
    func lateSpeakerAttributionUpdatesOpenBubble() {
        // Engines sometimes attach speaker labels only to finals — the
        // interim partials that opened the bubble carried none.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 200, sentenceAware: true)
        let engineID = UUID()

        let partial = Caption(
            id: engineID,
            source: .system,
            text: "some words",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate
        )
        let outA = splitter.process(partial, config: config)

        let final = Caption(
            id: engineID,
            source: .system,
            text: "some words",
            isFinal: true,
            startedAt: baseDate,
            updatedAt: baseDate.addingTimeInterval(0.3),
            speaker: 2
        )
        let outB = splitter.process(final, config: config)

        #expect(outA.count == 1)
        #expect(outB.count == 1)
        // Same bubble, now labelled.
        #expect(outA.first?.id == outB.first?.id)
        #expect(outB.first?.speaker == 2)
    }

    @Test("Speaker turn across an engine utterance roll closes the old bubble and opens a fresh one")
    func speakerTurnBreaksBubble() throws {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 400, sentenceAware: true)

        // Utterance A: speaker 0 says two engine utterances (roll without
        // speaker change must still aggregate).
        let a1 = Caption(id: UUID(), source: .system, text: "hello everyone", isFinal: true,
                         startedAt: baseDate, updatedAt: baseDate, speaker: 0)
        _ = splitter.process(a1, config: config)
        let a2 = Caption(id: UUID(), source: .system, text: "let's get started", isFinal: false,
                         startedAt: baseDate.addingTimeInterval(1), updatedAt: baseDate.addingTimeInterval(1), speaker: 0)
        let outA2 = splitter.process(a2, config: config)
        // Same speaker — aggregated into ONE open bubble.
        #expect(outA2.count == 1)
        #expect(outA2.first?.text == "hello everyone let's get started")
        #expect(outA2.first?.speaker == 0)
        let sharedBubbleID = outA2.first?.id

        // Utterance B: different speaker, new engine id → turn break.
        let b1 = Caption(id: UUID(), source: .system, text: "thanks for the intro", isFinal: false,
                         startedAt: baseDate.addingTimeInterval(2), updatedAt: baseDate.addingTimeInterval(2), speaker: 1)
        let outB = splitter.process(b1, config: config)

        #expect(outB.count == 2)

        let head = try #require(outB.first)
        let tail = try #require(outB.last)

        // Head: everything speaker 0 said so far, final, under the OLD
        // bubble id and OLD speaker.
        #expect(head.isFinal)
        #expect(head.id == sharedBubbleID)
        #expect(head.speaker == 0)
        #expect(head.text == "hello everyone let's get started")

        // Tail: only the new speaker's words, fresh bubble, new speaker.
        #expect(!tail.isFinal)
        #expect(tail.id != head.id)
        #expect(tail.speaker == 1)
        #expect(tail.text == "thanks for the intro")
    }

    @Test("Speaker turn break doesn't resurrect unconsumed old-speaker text into the new bubble")
    func speakerTurnDoesNotDoubleCount() {
        // The engine committed speaker 0's text as a final (Soniox-style
        // turn commit), then emitted speaker 1's utterance. The tail must
        // NOT re-show speaker 0's words.
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 400, sentenceAware: true)

        let commit = Caption(id: UUID(), source: .system, text: "speaker zero said this", isFinal: true,
                             startedAt: baseDate, updatedAt: baseDate, speaker: 0)
        _ = splitter.process(commit, config: config)

        let next = Caption(id: UUID(), source: .system, text: "and speaker one replies", isFinal: false,
                           startedAt: baseDate.addingTimeInterval(1), updatedAt: baseDate.addingTimeInterval(1), speaker: 1)
        let out = splitter.process(next, config: config)

        #expect(out.count == 2)
        #expect(out.first?.text == "speaker zero said this")
        #expect(out.last?.text == "and speaker one replies")
        #expect(out.last?.text.contains("speaker zero") == false,
                "Old speaker's text leaked into the new speaker's bubble: '\(out.last?.text ?? "")'")
    }

    @Test("maxChars split keeps the speaker label on head and tail")
    func splitCarriesSpeaker() throws {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 20, sentenceAware: true)

        let input = Caption(
            id: UUID(),
            source: .microphone,
            text: "First sentence. Second sentence here",
            isFinal: false,
            startedAt: baseDate,
            updatedAt: baseDate,
            speaker: 3
        )

        let out = splitter.process(input, config: config)
        #expect(out.count == 2)
        #expect(try #require(out.first).speaker == 3)
        #expect(try #require(out.last).speaker == 3)
    }

    @Test("Unlabelled captions (diarization off) behave exactly as before")
    func unlabelledCaptionsAggregate() {
        let splitter = BubbleSplitter()
        let config = BubbleSplitter.Config(maxChars: 400, sentenceAware: true)

        let a = Caption(id: UUID(), source: .microphone, text: "first utterance", isFinal: true,
                        startedAt: baseDate, updatedAt: baseDate)
        _ = splitter.process(a, config: config)
        let b = Caption(id: UUID(), source: .microphone, text: "second utterance", isFinal: false,
                        startedAt: baseDate.addingTimeInterval(1), updatedAt: baseDate.addingTimeInterval(1))
        let out = splitter.process(b, config: config)

        // No speaker labels → engine roll aggregates as it always did.
        #expect(out.count == 1)
        #expect(out.first?.text == "first utterance second utterance")
        #expect(out.first?.speaker == nil)
    }
}
