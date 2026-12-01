import Foundation

/// Post-process layer between `TranscriptionEngine` output and the chat
/// model. Each engine emits captions at its own cadence — WhisperKit cuts
/// sentences after ~30-50 chars, Deepgram on server endpointing, ElevenLabs
/// on server VAD (often 200-400 chars). This layer normalises that into a
/// single user-controlled bubble shape:
///
///   * **Aggregator** — when the engine emits a final, we don't pass it
///     through as a final. The bubble stays open and grows by appending
///     the text of subsequent engine utterances. The bubble only closes
///     (`isFinal=true`) when one of:
///       1. Accumulated text crosses `maxChars` → forced cut, head goes
///          out as final, tail keeps growing in a fresh bubble id.
///       2. Silence timeout elapses (handled by `CaptionStream`'s task,
///          which calls `liveBubble(for:)` to find the open bubble and
///          marks it final, then `forgetLive(source:)` here).
///
///   * **Splitter** — when accumulated text exceeds `maxChars` we cut at
///     the nearest sentence boundary within the wide safe zone (last
///     ~60% of the cap; abbreviations like "Mr." don't count), falling
///     back to a clause separator or word boundary in the narrow zone
///     (last ~30%). A single emit can cross the cap several times over —
///     the cut repeats until the remainder fits. Last-resort hard cut at
///     the cap if no boundary is in range.
///
/// State per source — engine keeps emitting partials/finals with its own
/// caption ids; we project everything onto our own ids and an offset that
/// lets us cleanly split a still-in-flight engine utterance.
///
/// Not threaded — `@MainActor` because every caller (`CaptionStream`)
/// already runs there.
@MainActor
final class BubbleSplitter {

    /// Inputs for one process call. Lifted to a struct so settings are read
    /// once per caption and not threaded through closures.
    struct Config {
        let maxChars: Int
        let sentenceAware: Bool
    }

    /// One per `CaptionSource`. Cleared when the silence task or the
    /// stream itself closes the bubble.
    private struct SourceState {
        /// Our id for the bubble currently visible in the chat. Starts as
        /// the engine's first id for this bubble, replaced by a fresh
        /// UUID after every mid-flight split.
        var ourId: UUID
        /// Wall-clock of the moment THIS bubble was first emitted into the
        /// UI. NOT the engine's phrase-start time. Used as `startedAt` on
        /// every emit for this bubble, so the chat's timeline sort places
        /// the bubble at "when it was created", independent of when the
        /// underlying engine phrase began. Refreshed every time `ourId` is
        /// minted (fresh state, split tail, or after `finalize(source:)`).
        var bubbleStartedAt: Date
        /// Text from previous engine utterances (or from a prior split's
        /// tail) that already belongs to this bubble. Won't change unless
        /// the next emit pushes us past maxChars and we re-split.
        var fixedPrefix: String
        /// Engine's id for the utterance currently being narrated.
        var engineId: UUID
        /// Number of characters of the current engine utterance's text
        /// that have already been shipped — either as part of a previous
        /// finalised head, or already merged into `fixedPrefix`. The live
        /// engine contribution for the next emit is
        /// `caption.text.dropFirst(engineConsumed)`.
        var engineConsumed: Int
        /// Snapshot of the engine's most recent caption.text — used so the
        /// live engine text can be reconstructed on every emit independent
        /// of partial replay quirks.
        var lastEngineText: String
        /// Wall-clock of last update. Read by the silence task in
        /// `CaptionStream` to decide when to close the bubble.
        var lastUpdatedAt: Date
        /// Diarization speaker this bubble belongs to (0-based). Sticky
        /// once set — only a speaker TURN (engine utterance roll with a
        /// different speaker) breaks the bubble. Engines may attach a
        /// speaker late (finals carry labels interim results lack), so
        /// pass-throughs adopt the incoming label while we're still
        /// unattributed.
        var speaker: Int?
        /// True when the engine called its utterance done AND the text we
        /// are showing ends on a sentence terminator — i.e. this is a
        /// natural place to close. `CaptionStream`'s silence task reads it
        /// (via `liveBubble`) and uses a shorter inactivity window, so a
        /// finished sentence doesn't sit open for the full timeout.
        var sentenceComplete: Bool
    }

    private var state: [CaptionSource: SourceState] = [:]

    func reset(source: CaptionSource) { state[source] = nil }
    func resetAll() { state.removeAll() }

    /// Returns zero or more captions to push into the chat:
    /// - none — incoming text was empty after trim.
    /// - one — pass-through (with our id) of the live bubble's current text.
    /// - two or more — split chain (maxChars crossed, possibly several
    ///   times over on a long single emit, or a diarization speaker turn):
    ///   every chunk except the last is a finalised head, the last chunk
    ///   stays live under the newest `ourId`.
    func process(_ caption: Caption, config: Config) -> [Caption] {
        let source = caption.source
        let captionText = caption.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !captionText.isEmpty else { return [] }

        // --- step 1: bring state up to date for the incoming caption ---
        if var s = state[source] {
            // Speaker TURN: this text is attributed to a different
            // diarized speaker than the open bubble. Close the bubble as
            // final under the OLD speaker and open a fresh one — the
            // lock-into-prefix step below would otherwise merge two people
            // into a single bubble. Checked BEFORE the engine-id branch so
            // it also catches a label the engine revises mid-utterance
            // (same utterance id, different speaker), which used to leave
            // the rest of the turn filed under the previous speaker.
            if let oldSpeaker = s.speaker, let newSpeaker = caption.speaker,
               oldSpeaker != newSpeaker {
                return closeAndReopen(source: source, state: s, incoming: caption, config: config)
            }

            if s.engineId != caption.id {
                // Engine has rolled to a new utterance. Lock the
                // UNCONSUMED portion of the previous engine text into the
                // fixed prefix — anything already shipped (via a prior
                // split's head or via `finalize(source:)`) stays out, so
                // a finalize-then-engine-roll path doesn't re-show the
                // pre-finalize content.
                let total = s.lastEngineText
                let unconsumed: String = {
                    guard s.engineConsumed < total.count else { return "" }
                    let idx = total.index(total.startIndex, offsetBy: s.engineConsumed)
                    return String(total[idx...])
                }()
                let liveOld = unconsumed.trimmingCharacters(in: .whitespacesAndNewlines)
                if !liveOld.isEmpty {
                    s.fixedPrefix = TranscriptText.join(s.fixedPrefix, liveOld)
                }
                s.engineId = caption.id
                s.engineConsumed = 0
            } else {
                // Same utterance, new text. Cloud engines only append, so
                // a raw character offset would be stable — Whisper
                // doesn't: it re-decodes the whole phrase every time, so
                // the span we already shipped can come back with a
                // different word or an extra comma. Re-anchor the offset
                // against the new string, otherwise the bubble repeats or
                // swallows a few characters after every split.
                s.engineConsumed = Self.resyncConsumed(
                    previous: s.lastEngineText,
                    next: caption.text,
                    consumed: s.engineConsumed
                )
            }
            // Late attribution: engines sometimes attach the speaker
            // label only on finals (interim results lack it). Adopt the
            // first label this bubble sees without breaking it.
            if s.speaker == nil, caption.speaker != nil {
                s.speaker = caption.speaker
            }
            s.lastEngineText = caption.text
            s.lastUpdatedAt = caption.updatedAt
            state[source] = s
        } else {
            // Fresh state for this source. Mint a NEW `ourId` (NOT the
            // engine's caption.id) — after a `forgetLive(source:)` the
            // engine may keep emitting under the same engine id, so
            // reusing it would collide with the already-final prior
            // bubble in `CaptionStream.captions`. Also stamp
            // `bubbleStartedAt = Date()` so the timeline sort places
            // this bubble at "now", not at the engine's phrase start.
            state[source] = SourceState(
                ourId: UUID(),
                bubbleStartedAt: Date(),
                fixedPrefix: "",
                engineId: caption.id,
                engineConsumed: 0,
                lastEngineText: caption.text,
                lastUpdatedAt: caption.updatedAt,
                speaker: caption.speaker,
                sentenceComplete: false
            )
        }

        var s = state[source]!

        // --- step 2: compute the live display text ---
        // Leading whitespace of the unconsumed engine text is trimmed for
        // display, but `engineConsumed` indexes the UNtrimmed text — track
        // it so split bookkeeping below doesn't land short.
        var liveLeadingWhitespace = 0
        let liveEngineText: String = {
            let total = s.lastEngineText
            guard total.count > s.engineConsumed else { return "" }
            let start = total.index(total.startIndex, offsetBy: s.engineConsumed)
            let raw = total[start...]
            liveLeadingWhitespace = raw.prefix(while: { $0.isWhitespace || $0.isNewline }).count
            return String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        }()
        let prefixTrim = s.fixedPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        // Script-aware join: no space between two CJK fragments.
        let displayText = TranscriptText.join(prefixTrim, liveEngineText)

        // --- step 3: split while we're over the cap ---
        // A single emit can arrive far over `maxChars` (ElevenLabs VAD
        // commits 200-400 chars at once; a speaker-turn re-entry reopens
        // with the incoming utterance). Cutting only once per emit left
        // the tail still over the cap until the next emit — or forever
        // when that emit was the last. Loop instead: each cut ships a
        // final head and carries the tail forward until it fits.
        var finals: [Caption] = []
        var currentPrefix = prefixTrim
        var currentLive = liveEngineText
        var currentLiveLeading = liveLeadingWhitespace
        var ourId = s.ourId
        var bubbleStart = s.bubbleStartedAt

        while true {
            let display = TranscriptText.join(currentPrefix, currentLive)
            guard display.count > config.maxChars else { break }
            guard let splitPos = Self.findSplitPosition(in: display,
                                                        maxChars: config.maxChars,
                                                        sentenceAware: config.sentenceAware)
            else { break }
            let headEnd = display.index(display.startIndex, offsetBy: splitPos)
            let head = display[..<headEnd].trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = display[headEnd...].trimmingCharacters(in: .whitespacesAndNewlines)
            // Degenerate cut (everything one side of the boundary was
            // whitespace): pass the over-cap text through as-is rather
            // than emit an empty bubble.
            if head.isEmpty || tail.isEmpty { break }

            finals.append(Caption(
                id: ourId,
                source: source,
                text: head,
                language: caption.language,
                isFinal: true,
                startedAt: bubbleStart,
                updatedAt: caption.updatedAt,
                speaker: s.speaker
            ))
            ourId = UUID()
            bubbleStart = Date()

            // For the tail, work out how much came from each side so
            // the next engine partial doesn't double-count.
            //
            // Layout of display = currentPrefix + sep + currentLive,
            // where sep is " " or "" (CJK boundary, see
            // `TranscriptText.join`).
            //
            // If splitPos <= currentPrefix.count: cut inside the prefix.
            //   tail = prefix[splitPos:] + sep + live text
            //   The whole live engine utterance stays in the tail, so it
            //   remains entirely "unconsumed" — engineConsumed stays where
            //   it was; we'll keep reading the engine's text past it into
            //   the new bubble. The unfinalised prefix remnant moves into
            //   fixedPrefix.
            // If splitPos > currentPrefix.count: cut inside the live
            //   engine text. The prefix is fully in this head; the tail
            //   is purely live text. Bump engineConsumed by the live
            //   characters that landed in the head so the next emit sees
            //   only the new tail and beyond.
            if splitPos <= currentPrefix.count {
                let prefixCutIdx = currentPrefix.index(currentPrefix.startIndex, offsetBy: splitPos)
                currentPrefix = String(currentPrefix[prefixCutIdx...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                let liveLandedInHead = max(0, currentLive.count - tail.count)
                s.engineConsumed += currentLiveLeading + liveLandedInHead
                currentLive = tail
                currentLiveLeading = 0
                currentPrefix = ""
            }
        }

        if !finals.isEmpty {
            let display = TranscriptText.join(currentPrefix, currentLive)
            s.ourId = ourId
            s.bubbleStartedAt = bubbleStart
            s.fixedPrefix = currentPrefix
            s.lastUpdatedAt = caption.updatedAt
            s.sentenceComplete = caption.isFinal
                && TranscriptText.endsWithSentenceTerminator(display)
            state[source] = s

            guard !display.isEmpty else { return finals }
            finals.append(Caption(
                id: ourId,
                source: source,
                text: display,
                language: caption.language,
                isFinal: false,
                startedAt: bubbleStart,
                updatedAt: caption.updatedAt,
                speaker: s.speaker
            ))
            return finals
        }

        // --- step 4: no split. Pass through as a live (not-final) update. ---
        // Crucially we override `isFinal=false` even when the engine said
        // true — that's the aggregator behaviour: the bubble stays open so
        // the next utterance can append to it.
        if displayText.isEmpty { return [] }

        // Record whether this is a natural close point so the silence
        // task can shorten its wait instead of always holding the bubble
        // open for the full inactivity timeout.
        s.sentenceComplete = caption.isFinal
            && TranscriptText.endsWithSentenceTerminator(displayText)
        state[source] = s

        let display = Caption(
            id: s.ourId,
            source: source,
            text: displayText,
            language: caption.language,
            isFinal: false,
            startedAt: s.bubbleStartedAt,
            updatedAt: caption.updatedAt,
            speaker: s.speaker
        )
        return [display]
    }

    /// Speaker-turn break: the open bubble described by `s` closes as
    /// final with everything it has shown so far (under the OLD
    /// speaker), and the incoming new-speaker utterance opens a fresh
    /// bubble seeded with its own text. Nothing of the old speaker's
    /// text carries over.
    private func closeAndReopen(
        source: CaptionSource,
        state s: SourceState,
        incoming caption: Caption,
        config: Config
    ) -> [Caption] {
        // Everything the current bubble has shown: fixed prefix plus the
        // unconsumed remainder of the previous engine utterance.
        let total = s.lastEngineText
        let unconsumed: String = {
            guard s.engineConsumed < total.count else { return "" }
            let idx = total.index(total.startIndex, offsetBy: s.engineConsumed)
            return String(total[idx...])
        }()
        let prefixTrim = s.fixedPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let liveOld = unconsumed.trimmingCharacters(in: .whitespacesAndNewlines)
        let headText = TranscriptText.join(prefixTrim, liveOld)

        // Mid-utterance label change: the engine kept the same utterance
        // id, so `caption.text` still contains everything the closing
        // bubble displayed. Mark that span consumed (re-anchored, because
        // the text may have been rewritten) so the new speaker's bubble
        // shows only what follows it. On a normal utterance roll there is
        // nothing to carry — the whole text is new.
        let carriedConsumed = s.engineId == caption.id
            ? Self.resyncConsumed(previous: total, next: caption.text, consumed: total.count)
            : 0

        // Fresh state seeded with the incoming utterance under the new
        // speaker.
        state[source] = SourceState(
            ourId: UUID(),
            bubbleStartedAt: Date(),
            fixedPrefix: "",
            engineId: caption.id,
            engineConsumed: carriedConsumed,
            lastEngineText: caption.text,
            lastUpdatedAt: caption.updatedAt,
            speaker: caption.speaker,
            sentenceComplete: false
        )

        var out: [Caption] = []
        if !headText.isEmpty {
            out.append(Caption(
                id: s.ourId,
                source: source,
                text: headText,
                language: caption.language,
                isFinal: true,
                startedAt: s.bubbleStartedAt,
                updatedAt: caption.updatedAt,
                speaker: s.speaker
            ))
        }
        // Re-enter with the fresh state so the new speaker's opening text
        // goes through the same maxChars / split path as any other emit.
        // Emitting it directly let a long turn-opening utterance bypass
        // the cap entirely. Recursion terminates: the state we just stored
        // carries `caption.speaker` and `caption.id`, so neither the
        // speaker-turn nor the engine-roll branch fires again.
        out.append(contentsOf: process(caption, config: config))
        return out
    }

    /// Snapshot for the silence-driven finaliser on `CaptionStream`.
    /// `sentenceComplete` tells it the bubble is already at a natural
    /// close point, so it can use a shorter inactivity window.
    func liveBubble(for source: CaptionSource) -> (id: UUID, lastUpdatedAt: Date, sentenceComplete: Bool)? {
        guard let s = state[source] else { return nil }
        return (s.ourId, s.lastUpdatedAt, s.sentenceComplete)
    }

    /// Drop all state for the source so the next emit starts completely
    /// fresh. Use this when the engine has TRULY moved on — e.g. the
    /// caller is sure a new phrase begins next. For mid-phrase finalises
    /// (screenshot, silence), prefer `finalize(source:)`, which keeps the
    /// engine bookkeeping but starts a fresh UI bubble.
    func forgetLive(source: CaptionSource) {
        state[source] = nil
    }

    /// Close the current UI bubble in-place: keep tracking what the
    /// engine has already shipped, but mint a fresh `ourId` +
    /// `bubbleStartedAt` so the next emit opens a new bubble at "now".
    ///
    /// Crucially `engineConsumed = lastEngineText.count`: any further
    /// emits with the same engine id show only NEW content past the
    /// cutoff, so a screenshot taken mid-phrase doesn't cause the
    /// already-spoken text to reappear in a duplicate bubble below the
    /// image.
    func finalize(source: CaptionSource) {
        guard var s = state[source] else { return }
        s.engineConsumed = s.lastEngineText.count
        s.fixedPrefix = ""
        s.ourId = UUID()
        s.bubbleStartedAt = Date()
        s.lastUpdatedAt = Date()
        s.sentenceComplete = false
        state[source] = s
    }

    // MARK: - Consumed-offset re-anchoring

    /// Length of the trailing slice used to re-locate the shipped prefix
    /// inside a rewritten engine text. Long enough to be unique in normal
    /// speech, short enough that one rewritten word doesn't destroy it.
    private static let resyncAnchorLength = 12

    /// Re-anchor `engineConsumed` against a possibly-rewritten engine text.
    ///
    /// `engineConsumed` is a character offset into the engine's current
    /// utterance marking everything we already shipped. Cloud engines only
    /// append to an in-flight utterance, so the offset stays valid.
    /// Whisper re-decodes the whole phrase on every interim update, so the
    /// shipped span can come back with a different word, one more comma or
    /// different capitalisation — and slicing the new string at the old
    /// offset then duplicates or swallows a few characters.
    ///
    /// Strategy: keep the offset when the prefix is unchanged; otherwise
    /// locate the tail of the shipped prefix in the new text (preferring
    /// the occurrence closest to the old offset) and cut there; if the
    /// anchor itself was rewritten, fall back to the old offset clamped to
    /// the new length — i.e. the previous behaviour.
    static func resyncConsumed(previous: String, next: String, consumed: Int) -> Int {
        guard consumed > 0 else { return 0 }
        if previous == next { return consumed }

        let prev = Array(previous)
        let new = Array(next)
        let shipped = min(consumed, prev.count)
        guard shipped > 0 else { return min(consumed, new.count) }

        // Unchanged prefix — nothing to do.
        if shipped <= new.count, Array(prev[0..<shipped]) == Array(new[0..<shipped]) {
            return consumed
        }

        let anchorLength = min(resyncAnchorLength, shipped)
        let anchor = Array(prev[(shipped - anchorLength)..<shipped])
        if let end = anchorEnd(of: anchor, in: new, nearest: consumed) {
            return end
        }
        return min(consumed, new.count)
    }

    /// End index (exclusive) of the occurrence of `anchor` in `text` whose
    /// end sits closest to `target`.
    private static func anchorEnd(of anchor: [Character], in text: [Character], nearest target: Int) -> Int? {
        guard !anchor.isEmpty, anchor.count <= text.count else { return nil }
        var best: Int?
        for start in 0...(text.count - anchor.count) {
            guard Array(text[start..<(start + anchor.count)]) == anchor else { continue }
            let end = start + anchor.count
            if let current = best, abs(current - target) <= abs(end - target) { continue }
            best = end
        }
        return best
    }

    // MARK: - Split-position search

    /// Returns an index into `text` at which to split. When `sentenceAware`,
    /// prefers cutting AFTER a sentence terminator (ASCII `.?!…` or CJK
    /// `。？！`) inside the wide safe zone (last ~60% of the cap), then after a
    /// clause separator (`,;:` / `，、；：`) in the narrow zone. Falls back to a
    /// whitespace cut, then a boundary between two CJK characters, then a
    /// hard cut at `maxChars`.
    static func findSplitPosition(in text: String, maxChars: Int, sentenceAware: Bool) -> Int? {
        let chars = Array(text)
        let length = chars.count
        guard length > maxChars else { return nil }

        // Two-tier safe zone. Sentence terminators get the WIDE window
        // (last ~60% of the cap) because a completed sentence is by far
        // the best cut in English, where sentences run long relative to
        // CJK ones: preferring a later comma inside a narrow window over
        // an earlier full stop cuts mid-sentence. Clause separators and
        // the whitespace/CJK fallbacks keep the NARROW window (~30%) so
        // bubbles don't collapse to tiny fragments.
        let sentenceFloor = max(maxChars * 2 / 5, 1)
        let fallbackFloor = max(maxChars * 7 / 10, 1)
        let upper = min(maxChars, length)

        // ASCII `.` / `,` are only boundaries when followed by whitespace,
        // a CJK char or end of text — `3.14` and `1,000` must not split.
        // Full-width punctuation is always a boundary. A `.` that belongs
        // to an abbreviation ("Mr. Smith") is never a boundary even
        // though a space follows it. Closing quotes/brackets between the
        // punctuation and the whitespace are looked through — the '.' in
        // `"stop." then` IS a boundary.
        func isPunctuationBoundary(_ i: Int) -> Bool {
            if TranscriptText.isCJK(chars[i]) { return true }
            if chars[i] == ".", TranscriptText.isAbbreviationDot(chars, at: i) {
                return false
            }
            var j = i + 1
            while j < length, TranscriptText.closingMarks.contains(chars[j]) {
                j += 1
            }
            guard j < length else { return true }
            let next = chars[j]
            return next.isWhitespace || TranscriptText.isCJK(next)
        }

        // Cut AFTER the terminator plus any closing quotes / brackets that
        // trail it, so a head never ends mid-quotation (`…"hello.` | `"…`).
        func boundaryAfter(_ pos: Int) -> Int {
            var end = pos + 1
            while end < upper, TranscriptText.closingMarks.contains(chars[end]) {
                end += 1
            }
            return end
        }

        if sentenceAware {
            if let pos = lastIndex(in: chars, lower: sentenceFloor, upperExclusive: upper, where: { i in
                TranscriptText.sentenceTerminators.contains(chars[i]) && isPunctuationBoundary(i)
            }) {
                return boundaryAfter(pos)
            }
            if let pos = lastIndex(in: chars, lower: fallbackFloor, upperExclusive: upper, where: { i in
                TranscriptText.clauseSeparators.contains(chars[i]) && isPunctuationBoundary(i)
            }) {
                return pos + 1
            }
        }

        if let pos = lastIndex(in: chars, lower: fallbackFloor, upperExclusive: upper, where: { chars[$0].isWhitespace }) {
            return pos + 1
        }

        // Chinese / Japanese have no spaces; any position right after a
        // CJK character is a legal (if not ideal) break.
        if let pos = lastIndex(in: chars, lower: fallbackFloor, upperExclusive: upper, where: { TranscriptText.isCJK(chars[$0]) }) {
            return pos + 1
        }

        return upper
    }

    private static func lastIndex(
        in chars: [Character],
        lower: Int,
        upperExclusive: Int,
        where predicate: (Int) -> Bool
    ) -> Int? {
        guard lower < upperExclusive, upperExclusive <= chars.count else { return nil }
        var i = upperExclusive - 1
        while i >= lower {
            if predicate(i) { return i }
            i -= 1
        }
        return nil
    }
}
