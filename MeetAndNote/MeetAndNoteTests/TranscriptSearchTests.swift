import Foundation
import SwiftUI
import Testing
@testable import MeetAndNote

/// Behaviour tests for `TranscriptSearchState` — matching surface (text +
/// translation, case/diacritic-insensitive), cursor navigation, and the
/// highlight painter. Feed plumbing (refresh wiring, scrolling) lives in
/// `ContentView` and isn't covered here.
@MainActor
@Suite("TranscriptSearchState")
struct TranscriptSearchTests {

    private func caption(
        _ text: String,
        translation: String? = nil,
        startedAt: Date = Date(timeIntervalSinceReferenceDate: 0)
    ) -> Caption {
        Caption(
            id: UUID(),
            source: .microphone,
            text: text,
            isFinal: true,
            startedAt: startedAt,
            updatedAt: startedAt,
            translation: translation
        )
    }

    // MARK: - Matching

    @Test("refresh() collects matching captions in feed order")
    func refreshCollectsMatchesInOrder() {
        let search = TranscriptSearchState()
        search.present()
        search.query = "release"

        let a = caption("The release notes are ready", startedAt: Date(timeIntervalSinceReferenceDate: 10))
        let b = caption("No match here", startedAt: Date(timeIntervalSinceReferenceDate: 20))
        let c = caption("Release date slipped", startedAt: Date(timeIntervalSinceReferenceDate: 30))

        search.refresh(captions: [a, b, c])

        #expect(search.matchIDs == [a.id, c.id])
        #expect(search.currentMatchID == a.id)
        #expect(search.matchCountLabel == "1/2")
    }

    @Test("Matching is case- and diacritic-insensitive over text and translation")
    func matchingIsCaseAndDiacriticInsensitive() {
        let needle = "cafe"
        #expect(TranscriptSearchState.matches(
            caption: caption("Let's meet at the Café"), needle: needle))
        #expect(TranscriptSearchState.matches(
            caption: caption("nothing", translation: "CAFÉ central"), needle: needle))
        #expect(!TranscriptSearchState.matches(
            caption: caption("nothing", translation: "unrelated"), needle: needle))
        #expect(!TranscriptSearchState.matches(caption: caption("cafeteria"), needle: "cafes"))
        #expect(!TranscriptSearchState.matches(caption: caption("anything"), needle: ""))
    }

    @Test("Blank/whitespace query matches nothing and reports not engaged")
    func blankQueryMatchesNothing() {
        let search = TranscriptSearchState()
        search.present()
        search.query = "   \t "

        search.refresh(captions: [caption("anything")])

        #expect(!search.isEngaged)
        #expect(search.matchIDs.isEmpty)
        #expect(search.currentMatchID == nil)
    }

    // MARK: - Navigation

    @Test("next/previous wrap around and report the cursor position")
    func navigationWrapsAround() {
        let search = TranscriptSearchState()
        search.present()
        search.query = "hit"

        let a = caption("hit one", startedAt: Date(timeIntervalSinceReferenceDate: 10))
        let b = caption("hit two", startedAt: Date(timeIntervalSinceReferenceDate: 20))
        let c = caption("hit three", startedAt: Date(timeIntervalSinceReferenceDate: 30))

        search.refresh(captions: [a, b, c])
        #expect(search.currentMatchID == a.id)

        search.nextMatch()
        #expect(search.currentMatchID == b.id)

        search.nextMatch()
        #expect(search.currentMatchID == c.id)

        search.nextMatch()   // wraps
        #expect(search.currentMatchID == a.id)

        search.previousMatch()   // wraps backwards
        #expect(search.currentMatchID == c.id)
        #expect(search.matchCountLabel == "3/3")
    }

    @Test("No matches: navigation is a no-op and counter shows 0")
    func navigationWithoutMatches() {
        let search = TranscriptSearchState()
        search.present()
        search.query = "zzz"

        search.refresh(captions: [caption("a"), caption("b")])
        search.nextMatch()
        search.previousMatch()

        #expect(search.matchIDs.isEmpty)
        #expect(search.currentMatchID == nil)
        #expect(search.matchCountLabel == "0")
    }

    @Test("Query change keeps the cursor on the same caption when it still matches")
    func refreshKeepsCursorOnSameCaption() {
        let search = TranscriptSearchState()
        search.present()
        search.query = "release"

        let a = caption("release one", startedAt: Date(timeIntervalSinceReferenceDate: 10))
        let b = caption("release two", startedAt: Date(timeIntervalSinceReferenceDate: 20))

        search.refresh(captions: [a, b])
        search.nextMatch()
        #expect(search.currentMatchID == b.id)

        // Narrowing the query — b still matches, cursor should stay put.
        search.query = "release t"
        search.refresh(captions: [a, b])
        #expect(search.currentMatchID == b.id)
        #expect(search.matchCountLabel == "1/1")
    }

    @Test("Live refresh drops captions that stopped matching and clamps the cursor")
    func refreshDropsStaleMatches() {
        let search = TranscriptSearchState()
        search.present()
        search.query = "call"

        let a = caption("call one", startedAt: Date(timeIntervalSinceReferenceDate: 10))
        let b = caption("call two", startedAt: Date(timeIntervalSinceReferenceDate: 20))

        search.refresh(captions: [a, b])
        search.nextMatch()
        #expect(search.currentMatchID == b.id)

        // b is deleted from the transcript.
        search.refresh(captions: [a])
        #expect(search.currentMatchID == a.id)
        #expect(search.matchIDs == [a.id])
    }

    @Test("dismiss() clears query and matches")
    func dismissClearsState() {
        let search = TranscriptSearchState()
        search.present()
        search.query = "x"
        search.refresh(captions: [caption("x")])

        search.dismiss()

        #expect(!search.isPresented)
        #expect(search.query.isEmpty)
        #expect(search.matchIDs.isEmpty)
        #expect(search.currentMatchID == nil)
        #expect(!search.isEngaged)
    }

    // MARK: - Highlighting

    @Test("highlighted() paints every hit and preserves the text content")
    func highlightPaintsEveryHit() {
        let painted = TranscriptSearchState.highlighted(
            "Deploy the API. Then deploy the UI.",
            needle: "deploy",
            strong: false
        )

        let plain = String(painted.characters)
        #expect(plain == "Deploy the API. Then deploy the UI.")

        var hits = 0
        for run in painted.runs where run.backgroundColor != nil {
            hits += 1
        }
        #expect(hits == 2)
    }

    @Test("highlighted() strong variant paints solid yellow with black text")
    func strongHighlightUsesSolidYellow() {
        let painted = TranscriptSearchState.highlighted("Find me", needle: "find", strong: true)

        var strongHits = 0
        for run in painted.runs where run.backgroundColor == .yellow {
            #expect(run.foregroundColor == .black)
            strongHits += 1
        }
        #expect(strongHits == 1)
        #expect(String(painted.characters) == "Find me")
    }

    @Test("highlighted() with no hit returns plain attributed text")
    func highlightWithoutHitIsPlain() {
        let painted = TranscriptSearchState.highlighted("abc", needle: "xyz", strong: true)
        #expect(String(painted.characters) == "abc")
        #expect(painted.runs.allSatisfy { $0.backgroundColor == nil })
    }
}
