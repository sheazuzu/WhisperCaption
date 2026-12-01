import Foundation
import Testing
@testable import MeetAndNote

@MainActor
@Suite("Minutes export")
struct MinutesExportTests {
    @Test("Markdown preserves custom block order instead of regrouping semantics")
    func markdownPreservesDocumentLayout() throws {
        let minutes = try fixtureMinutes(blocks: [
            block(kind: "heading", text: "First custom section", semantic: "action"),
            block(kind: "paragraph", text: "A paragraph in the requested place", semantic: "background"),
            block(kind: "list", text: "Follow through", items: ["Assign owner", "Confirm timing"], semantic: "action"),
            block(kind: "table", headers: ["Owner", "Task"], rows: [["Ari", "Review"]], semantic: "decision"),
            block(kind: "heading", text: "Last custom section", semantic: "discussion")
        ])
        let output = try MinutesMarkdown.render(minutes)
        let first = try #require(output.range(of: "## First custom section"))
        let paragraph = try #require(output.range(of: "A paragraph in the requested place"))
        let list = try #require(output.range(of: "- Assign owner\n- Confirm timing"))
        let table = try #require(output.range(of: "| Owner | Task |\n| --- | --- |\n| Ari | Review |"))
        let last = try #require(output.range(of: "## Last custom section"))
        #expect(first.lowerBound < paragraph.lowerBound)
        #expect(paragraph.lowerBound < list.lowerBound)
        #expect(list.lowerBound < table.lowerBound)
        #expect(table.lowerBound < last.lowerBound)
        #expect(output.components(separatedBy: "**Operator-provided background.**").count == 2)
        #expect(output.contains("A paragraph in the requested place\n\n**Operator-provided background.**"))
    }

    @Test("Markdown exports results, not private configuration or instructions")
    func markdownDoesNotExportPrivatePromptOrTemplate() throws {
        let minutes = try fixtureMinutes(blocks: [block(kind: "paragraph", text: "Public summary")])
        let output = try MinutesMarkdown.render(minutes)
        #expect(output.contains("# Weekly review"))
        #expect(output.contains("Public summary"))
        #expect(!output.contains("PRIVATE_ADDITIONAL_PROMPT"))
        #expect(!output.contains("PRIVATE_TEMPLATE_DRAFT"))
        #expect(!output.contains("PRIVATE_BACKGROUND_DRAFT"))
        #expect(!output.contains("PRIVATE_CLIENT_DRAFT"))
        #expect(!output.contains("PRIVATE_PARTICIPANTS_DRAFT"))
        #expect(!output.contains(minutes.inputFingerprint))
        #expect(output.contains("AI-generated"))
        #expect(output.contains("**Session created:**"))
        #expect(!output.contains("**Meeting started:**"))
        #expect(!output.contains("**Operator-provided background.**"))
        #expect(output.contains("**Generated:**"))
    }

    @Test("Untrusted Markdown, HTML, remote images and JavaScript links stay text")
    func markdownNeutralizesActiveContent() throws {
        let text = "![remote](https://example.test/p.png)\n<script>alert(1)</script>\n<javascript:alert(1)>\n[x](javascript:evil)\n`code` \\ [brackets] &lt;tag&gt;"
        let minutes = try fixtureMinutes(blocks: [block(kind: "paragraph", text: text)])
        let output = try MinutesMarkdown.render(minutes)
        #expect(output.contains(#"\!\[remote\]\(https&#58;//example\.test/p\.png\)"#))
        #expect(output.contains("&lt;script&gt;"))
        #expect(output.contains("&lt;javascript&#58;"))
        #expect(output.contains(#"\[x\]\(javascript&#58;evil\)"#))
        #expect(output.contains(#"\`code\` \\ \[brackets\]"#))
        #expect(output.contains("&amp;lt;tag&amp;gt;"))
        #expect(!output.contains("![remote]"))
        #expect(!output.contains("<script>"))
        #expect(!output.contains("<javascript:"))
    }

    @Test("Table cells cannot inject columns, lines, HTML or Markdown")
    func markdownEscapesTableContext() throws {
        let minutes = try fixtureMinutes(blocks: [block(
            kind: "table",
            headers: ["Owner|name", "Action"],
            rows: [["A|B\r\nC\\D", "`x` [y] <img>"]]
        )])
        let output = try MinutesMarkdown.render(minutes)
        #expect(output.contains("| Owner&#124;name | Action |\n| --- | --- |"))
        #expect(output.contains(#"| A&#124;B C\\D | \`x\` \[y\] &lt;img&gt; |"#))
        #expect(!output.contains("\r"))
        #expect(!output.contains("<img>"))
    }

    @Test("Citations use saved original sources and are numbered once")
    func markdownUsesOriginalSources() throws {
        let minutes = try fixtureMinutes(blocks: [
            block(kind: "paragraph", text: "Model summary", sourceIDs: ["00000000-0000-0000-0000-000000000002"]),
            block(kind: "paragraph", text: "Another summary", sourceIDs: ["00000000-0000-0000-0000-000000000001", "00000000-0000-0000-0000-000000000002"])
        ])
        let output = try MinutesMarkdown.render(minutes)
        #expect(output.contains("**Sources:** 1"))
        #expect(output.contains("**Sources:** 2, 1"))
        #expect(output.contains("> Original second quote"))
        #expect(output.contains("> Original first quote"))
        #expect(output.contains("Provisional transcript"))
        #expect(output.components(separatedBy: "### Source 1 ·").count == 2)
        #expect(output.components(separatedBy: "### Source 2 ·").count == 2)
        #expect(!output.contains("> Model summary"))
    }

    @Test("Staleness is explicit and opt in")
    func markdownMarksStaleResults() throws {
        let minutes = try fixtureMinutes(blocks: [block(kind: "paragraph", text: "Summary")])
        #expect(try !MinutesMarkdown.render(minutes).contains("**Out of date:**"))
        #expect(try MinutesMarkdown.render(minutes, isStale: true).contains("**Out of date:**"))
    }

    @Test("Invalid table shapes and unknown source references cannot render")
    func markdownRejectsInvalidDocuments() throws {
        #expect(throws: (any Error).self) {
            let minutes = try fixtureMinutes(blocks: [block(kind: "table", headers: ["One", "Two"], rows: [["Only one"]])])
            _ = try MinutesMarkdown.render(minutes)
        }
        #expect(throws: (any Error).self) {
            let minutes = try fixtureMinutes(blocks: [block(kind: "paragraph", text: "Unsupported", sourceIDs: ["00000000-0000-0000-0000-000000000003"])])
            _ = try MinutesMarkdown.render(minutes)
        }
    }

    @Test("Legacy payload initializer does not add minutes")
    func legacyPayloadDefaultsToTranscriptOnly() throws {
        let temp = try TempHistory.make(suffix: "legacy-export")
        defer { temp.cleanup() }
        let session = CaptionFixtures.session(id: "legacy-export", captionCount: 2)
        let payload = ChatExporter.Payload(
            session: session,
            imageStore: temp.store.imageStore(forSessionID: session.id)
        )
        #expect(payload.minutesMarkdown == nil)
        #expect(payload.session == session)
    }

    @Test("ZIP keeps transcript and screenshot and only adds supplied minutes")
    func archiveIncludesOptionalMinutesAndOriginalScreenshot() throws {
        let temp = try TempHistory.make(suffix: "minutes-archive")
        defer { temp.cleanup() }
        var session = CaptionFixtures.session(id: "minutes-archive", captionCount: 1)
        let imageStore = temp.store.imageStore(forSessionID: session.id)
        let filename = try imageStore.save(pngData: CaptionFixtures.tinyPNG)
        session.captions.append(CaptionFixtures.caption(text: "Snapshot", imageFilename: filename))
        temp.store.save(session)
        let destination = temp.directory.appendingPathComponent("with-minutes.zip")
        let markdown = "# Saved meeting minutes\n\nA verified result.\n"
        let payload = ChatExporter.Payload(session: session, imageStore: imageStore, minutesMarkdown: markdown)

        try ChatExporter.export(payload, to: destination)

        let entries = try archiveEntryNames(Data(contentsOf: destination))
        #expect(entries.contains { $0.hasSuffix("/chat.md") || $0 == "chat.md" })
        #expect(entries.contains { $0.hasSuffix("/minutes.md") || $0 == "minutes.md" })
        #expect(entries.contains { $0.hasSuffix("media/\(filename)") })
        #expect(try imageStore.load(filename: filename) == CaptionFixtures.tinyPNG)
        #expect(ChatExporter.markdown(for: session).contains("media/\(filename)"))
    }

    @Test("Replacing a ZIP with a legacy export leaves no old minutes")
    func legacyArchiveReplacementOmitsMinutes() throws {
        let temp = try TempHistory.make(suffix: "replace-export")
        defer { temp.cleanup() }
        let session = CaptionFixtures.session(id: "replace-export", captionCount: 1)
        let imageStore = temp.store.imageStore(forSessionID: session.id)
        let destination = temp.directory.appendingPathComponent("export.zip")
        try ChatExporter.export(
            .init(session: session, imageStore: imageStore, minutesMarkdown: "# Previous minutes\n"),
            to: destination
        )

        try ChatExporter.export(.init(session: session, imageStore: imageStore), to: destination)

        let entries = try archiveEntryNames(Data(contentsOf: destination))
        #expect(entries.contains { $0.hasSuffix("/chat.md") || $0 == "chat.md" })
        #expect(!entries.contains { $0.hasSuffix("/minutes.md") || $0 == "minutes.md" })
        let remaining = try FileManager.default.contentsOfDirectory(atPath: temp.directory.path)
        #expect(!remaining.contains { $0.hasPrefix(".meetandnote-export-") })
    }

    private func block(
        kind: String,
        text: String = "",
        items: [String] = [],
        headers: [String] = [],
        rows: [[String]] = [],
        semantic: String = "discussion",
        sourceIDs: [String] = ["00000000-0000-0000-0000-000000000001"]
    ) -> [String: Any] {
        [
            "kind": kind, "semantic": semantic, "text": text,
            "items": items, "headers": headers, "rows": rows, "sourceIDs": sourceIDs
        ]
    }

    private func fixtureMinutes(blocks: [[String: Any]]) throws -> MeetingMinutes {
        var configuration = MinutesConfiguration()
        configuration.context.title = "Weekly review"
        configuration.context.background = "PRIVATE_BACKGROUND_DRAFT"
        configuration.context.client = "PRIVATE_CLIENT_DRAFT"
        configuration.context.participants = "PRIVATE_PARTICIPANTS_DRAFT"
        configuration.additionalPrompt = "PRIVATE_ADDITIONAL_PROMPT"
        configuration.formatTemplate = "PRIVATE_TEMPLATE_DRAFT"
        let encodedConfiguration = try JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration))
        let object: [String: Any] = [
            "schemaVersion": 1,
            "sessionID": "fixture-minutes",
            "sessionCreatedAt": 1_000.0,
            "generatedAt": 1_100.0,
            "providerID": "openai",
            "requestedModel": "test-model",
            "actualModels": ["test-model-actual"],
            "inputFingerprint": String(repeating: "a", count: 64),
            "configuration": encodedConfiguration,
            "document": ["blocks": blocks],
            "sources": [
                ["id": "00000000-0000-0000-0000-000000000001", "text": "Original first quote", "source": "microphone", "startedAt": 1_001.0, "isFinal": true],
                ["id": "00000000-0000-0000-0000-000000000002", "text": "Original second quote", "source": "system", "startedAt": 1_002.0, "isFinal": false]
            ],
            "promptVersion": 1
        ]
        return try JSONDecoder().decode(MeetingMinutes.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func archiveEntryNames(_ data: Data) throws -> [String] {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { throw TestError("ZIP is truncated") }
        func uint16(at offset: Int) -> Int {
            Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        }
        func uint32(at offset: Int) -> Int {
            uint16(at: offset) | uint16(at: offset + 2) << 16
        }
        let lowerBound = max(0, bytes.count - 65_557)
        guard let end = stride(from: bytes.count - 22, through: lowerBound, by: -1).first(where: {
            uint32(at: $0) == 0x06054b50
        }) else { throw TestError("ZIP directory is missing") }
        let count = uint16(at: end + 10)
        let directorySize = uint32(at: end + 12)
        var offset = uint32(at: end + 16)
        guard offset <= end, directorySize <= end - offset else {
            throw TestError("ZIP directory is outside the archive")
        }
        let directoryEnd = offset + directorySize
        var names: [String] = []
        for _ in 0..<count {
            guard offset + 46 <= directoryEnd, uint32(at: offset) == 0x02014b50 else {
                throw TestError("Invalid ZIP directory entry")
            }
            let nameLength = uint16(at: offset + 28)
            let extraLength = uint16(at: offset + 30)
            let commentLength = uint16(at: offset + 32)
            let nameStart = offset + 46
            let next = nameStart + nameLength + extraLength + commentLength
            guard next <= directoryEnd,
                  let name = String(bytes: bytes[nameStart..<(nameStart + nameLength)], encoding: .utf8) else {
                throw TestError("Invalid ZIP entry name")
            }
            names.append(name)
            offset = next
        }
        return names
    }
}
