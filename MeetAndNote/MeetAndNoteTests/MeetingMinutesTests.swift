import Foundation
import Testing
@testable import MeetAndNote

@MainActor
@Suite("Meeting minutes data and persistence")
struct MeetingMinutesTests {
    @Test("Snapshot excludes images and translations but keeps provisional speech")
    func snapshotContent() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let speech = Caption(source: .system, text: "proposal", isFinal: false, startedAt: date, translation: "译文", translationLanguage: .en)
        let image = Caption(source: .system, text: "Snapshot", isFinal: true, imageFilename: "legacy.png")
        let value = try TranscriptSnapshot(sessionID: "test", sessionCreatedAt: date, captions: [image, speech], configuration: .init())
        #expect(value.sources.count == 1)
        #expect(value.sources[0].text == "proposal")
        #expect(value.unfinishedCount == 1)
        var changed = speech
        changed.translation = "另一译文"
        changed.updatedAt = Date()
        let translated = try TranscriptSnapshot(sessionID: "test", sessionCreatedAt: date, captions: [changed], configuration: .init())
        #expect(value.fingerprint == translated.fingerprint)
        var config = MinutesConfiguration()
        config.context.client = "new client"
        let different = try TranscriptSnapshot(sessionID: "test", sessionCreatedAt: date, captions: [speech], configuration: config)
        #expect(value.fingerprint != different.fingerprint)
    }

    @Test("Section labels need no evidence but factual headings still do")
    func sectionLabelEvidence() throws {
        for title in ["明确决策", "行动项", "Confirmed decisions", "Action items"] {
            let document = MinutesDocument(blocks: [.init(kind: .heading, semantic: .decision, text: title,
                items: [], headers: [], rows: [], sourceIDs: [])])
            try document.validated(sources: [])
        }
        let factualHeading = MinutesDocument(blocks: [.init(kind: .heading, semantic: .decision, text: "已决定签约",
            items: [], headers: [], rows: [], sourceIDs: [])])
        #expect(throws: MinutesError.self) { try factualHeading.validated(sources: []) }
        let invalidReference = MinutesDocument(blocks: [.init(kind: .heading, semantic: .decision, text: "明确决策",
            items: [], headers: [], rows: [], sourceIDs: [UUID().uuidString])])
        do { try invalidReference.validated(sources: []); Issue.record("Expected invalid citation") }
        catch MinutesError.invalidCitation(let block) { #expect(block == 1) }
    }

    @Test("A decision requires finalized transcript evidence, not only context")
    func provisionalDecisionRejected() throws {
        let source = MinutesSource(id: UUID().uuidString, text: "maybe", source: "system", startedAt: Date(), isFinal: false)
        let document = MinutesDocument(blocks: [.init(kind: .paragraph, semantic: .decision, text: "confirmed", items: [], headers: [], rows: [], sourceIDs: [source.id])])
        #expect(throws: MinutesError.self) { try document.validated(sources: [source]) }
    }

    @Test("Side files do not change session JSON and survive reopening")
    func independentPersistence() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let session = ChatSession(id: "minutes-store", createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        temp.store.save(session)
        let json = temp.store.sessionFolderURL(for: session.id).appendingPathComponent("session.json")
        let original = try Data(contentsOf: json)
        let store = MinutesStore(history: temp.store)
        var input = MinutesConfiguration()
        input.context.client = "local only"
        try store.saveInput(input, sessionID: session.id, createdAt: session.createdAt)
        #expect(try Data(contentsOf: json) == original)
        #expect(try MinutesStore(history: temp.store).loadInput(sessionID: session.id) == input)
        #expect(temp.store.index.first!.onDiskBytes > original.count)
    }

    @Test("A deleted and recreated session cannot accept an old write")
    func generationTokenGuardsRecreation() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let session = ChatSession(id: "same-session", createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        temp.store.save(session)
        let token = try temp.store.minutesSessionToken(id: session.id)
        temp.store.delete(id: session.id)
        temp.store.save(session)
        let store = MinutesStore(history: temp.store)
        #expect(throws: MinutesError.self) {
            try store.saveInput(.init(), sessionID: session.id, createdAt: session.createdAt, token: token)
        }
        #expect(try store.loadInput(sessionID: session.id) == nil)
    }

    @Test("Missing sessions and unsafe paths never create side files")
    func rejectsUnsafePaths() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let store = MinutesStore(history: temp.store)
        #expect(throws: MinutesError.self) { try store.saveInput(.init(), sessionID: "missing", createdAt: Date()) }
        #expect(throws: MinutesError.self) { _ = try store.loadInput(sessionID: "../outside") }
        #expect(!FileManager.default.fileExists(atPath: temp.directory.appendingPathComponent("missing").path))
    }

    @Test("Symbolic links and malformed documents do not overwrite user data")
    func rejectsSymlinksAndCorruption() throws {
        let temp = try TempHistory.make()
        defer { temp.cleanup() }
        let session = ChatSession(id: "safe-session")
        temp.store.save(session)
        let store = MinutesStore(history: temp.store)
        let file = temp.store.sessionFolderURL(for: session.id).appendingPathComponent("minutes-input.json")
        let target = temp.directory.appendingPathComponent("target.txt")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(throws: MinutesError.self) { try store.saveInput(.init(), sessionID: session.id, createdAt: session.createdAt) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "keep")
        try FileManager.default.removeItem(at: file)
        try Data("broken".utf8).write(to: file)
        #expect(throws: MinutesError.self) { try store.saveInput(.init(), sessionID: session.id, createdAt: session.createdAt) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "broken")
    }

    @Test("Default preferences remain within the supplied history fixture")
    func preferenceIsolation() throws {
        let first = try TempHistory.make()
        let second = try TempHistory.make()
        defer { first.cleanup(); second.cleanup() }
        let store = MinutesStore(history: first.store)
        try store.saveDefaults(MinutesDefaults(formatTemplate: "# Custom", additionalPrompt: "brief"))
        #expect(try store.loadDefaults()?.formatTemplate == "# Custom")
        #expect(try MinutesStore(history: second.store).loadDefaults() == nil)
        #expect(store.preferencesDirectory.path.hasPrefix(first.directory.path))
    }
}
