import AppKit
import SwiftUI
import Testing
@testable import MeetAndNote

@MainActor
@Suite("Selectable minutes reading")
struct MinutesReadingTests {
    private func fixture(blocks: [MinutesBlock]) -> MeetingMinutes {
        var configuration = MinutesConfiguration()
        configuration.context.title = "合成会议"
        configuration.additionalPrompt = "PRIVATE_PROMPT"
        configuration.context.background = "PRIVATE_BACKGROUND"
        let source = MinutesSource(id: "00000000-0000-0000-0000-000000000001", text: "原始讨论内容",
                                   source: "system", startedAt: Date(timeIntervalSince1970: 1_700_000_000), isFinal: true)
        return MeetingMinutes(sessionID: "reading-test", sessionCreatedAt: source.startedAt, generatedAt: source.startedAt,
            providerID: "deepseek", requestedModel: "test-model", actualModels: ["test-model"],
            inputFingerprint: String(repeating: "a", count: 64), configuration: configuration,
            document: MinutesDocument(blocks: blocks), sources: [source])
    }

    @Test("A single text document supports selection spanning paragraphs")
    func continuousText() {
        let minutes = fixture(blocks: [
            .init(kind: .heading, semantic: .discussion, text: "讨论重点", items: [], headers: [], rows: [], sourceIDs: []),
            .init(kind: .paragraph, semantic: .discussion, text: "第一段内容", items: [], headers: [], rows: [], sourceIDs: []),
            .init(kind: .list, semantic: .discussion, text: "后续工作", items: ["第二段内容", "第三段内容"], headers: [], rows: [], sourceIDs: [])
        ])
        let document = MinutesReadingDocument(minutes: minutes, isStale: false)
        let text = document.text.string as NSString
        let start = text.range(of: "第一段内容").location
        let end = NSMaxRange(text.range(of: "第三段内容"))
        let selection = document.text.attributedSubstring(from: NSRange(location: start, length: end - start)).string
        #expect(selection.contains("第一段内容"))
        #expect(selection.contains("第二段内容"))
        #expect(selection.contains("第三段内容"))
        #expect(!selection.contains("##"))
        #expect(!text.contains("PRIVATE_PROMPT"))
        #expect(!text.contains("PRIVATE_BACKGROUND"))
    }

    @Test("Existing tables become labeled text without losing cells")
    func tableAsText() {
        let minutes = fixture(blocks: [.init(kind: .table, semantic: .discussion, text: "行动项", items: [],
            headers: ["事项", "负责人", "期限"], rows: [["交付原型", "甲", "未明确"], ["复核", "乙", "周五"]], sourceIDs: [])])
        let value = MinutesReadingDocument(minutes: minutes, isStale: false).text.string
        #expect(value.contains("1. 事项：交付原型\n   负责人：甲\n   期限：未明确"))
        #expect(value.contains("2. 事项：复核\n   负责人：乙\n   期限：周五"))
        #expect(!value.contains("|"))
    }

    @Test("References stay outside selectable and copied text")
    func inlineCitations() {
        let id = "00000000-0000-0000-0000-000000000001"
        let block = MinutesBlock(kind: .paragraph, semantic: .discussion, text: "要点", items: [], headers: [], rows: [], sourceIDs: [id])
        let minutes = fixture(blocks: [block, block])
        let document = MinutesReadingDocument(minutes: minutes, isStale: false)
        #expect(document.sources.count == 1)
        #expect(document.text.string.components(separatedBy: "要点\n\n").count == 3)
        #expect(!document.text.string.contains("[1]"))
        #expect(!document.text.string.contains("[编号]"))
        var links = 0
        document.text.enumerateAttribute(.link, in: NSRange(location: 0, length: document.text.length)) { value, _, _ in
            if value != nil { links += 1 }
        }
        #expect(links == 0)
        #expect(document.source(for: URL(string: "minutes-source://citation/1")!)?.text == "原始讨论内容")
        for address in ["https://example.test/1", "file:///private/1", "minutes-source://citation/999", "minutes-source://citation/1?x=2"] {
            #expect(document.source(for: URL(string: address)!) == nil)
        }
    }

    @Test("Untrusted body text never becomes an active external link")
    func literalContent() {
        let content = "[恶意链接](https://example.test) <script>test</script> https://example.test"
        let minutes = fixture(blocks: [.init(kind: .paragraph, semantic: .discussion, text: content, items: [], headers: [], rows: [], sourceIDs: [])])
        let document = MinutesReadingDocument(minutes: minutes, isStale: true)
        #expect(document.text.string.contains(content))
        #expect(document.text.string.contains("可能过期"))
        var links = 0
        document.text.enumerateAttribute(.link, in: NSRange(location: 0, length: document.text.length)) { value, _, _ in
            if value != nil { links += 1 }
        }
        #expect(links == 0)
    }

    @Test("Native reader is selectable across paragraphs and follows available width")
    func nativeReader() throws {
        let string = "第一段\n\n第二段\n\n第三段"
        let host = NSHostingView(rootView: MinutesTextView(content: NSAttributedString(string: string)))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 320)
        host.layoutSubtreeIfNeeded()
        func findText(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            for child in view.subviews { if let text = findText(child) { return text } }
            return nil
        }
        let text = try #require(findText(host))
        #expect(text.isSelectable)
        #expect(!text.isEditable)
        #expect(!text.isAutomaticLinkDetectionEnabled)
        #expect(text.textContainer?.widthTracksTextView == true)
        #expect(text.frame.width > 0)
        let range = NSRange(location: 1, length: (string as NSString).length - 2)
        text.setSelectedRange(range)
        #expect(text.selectedRange() == range)
        #expect(text.attributedString().attributedSubstring(from: range).string.contains("第二段"))
    }

    @Test("Default generation favors structured text rather than tables")
    func proseDefault() {
        #expect(MinutesConfiguration.defaultTemplate.contains("不使用表格"))
        #expect(!MinutesConfiguration.defaultTemplate.contains("用表格列出"))
        #expect(MinutesGenerator.systemPrompt.contains("Prefer structured prose"))
    }
}
