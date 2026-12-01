import AppKit
import SwiftUI

@MainActor
struct MinutesReadingDocument {
    let text: NSAttributedString
    let sources: [MinutesSource]

    init(minutes: MeetingMinutes, isStale: Bool) {
        let output = NSMutableAttributedString(string: "")
        var orderedSources: [MinutesSource] = []
        var numbers: [String: Int] = [:]
        let available = Dictionary(minutes.sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        paragraph.paragraphSpacing = 8
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
        ]
        func append(_ string: String, font: NSFont? = nil) {
            var attributes = base
            if let font { attributes[.font] = font }
            output.append(NSAttributedString(string: string, attributes: attributes))
        }
        let title = minutes.configuration.context.title.trimmingCharacters(in: .whitespacesAndNewlines)
        append(title.isEmpty ? "会议纪要\n" : title + "\n", font: .systemFont(ofSize: 23, weight: .semibold))
        append("AI 生成，请核对。\n")
        if isStale { append("注意：输入已变化，这份纪要可能过期。\n") }
        append("\n")
        for block in minutes.document.blocks {
            if block.semantic == .background { append("（操作者提供的背景）") }
            switch block.kind {
            case .heading:
                append(block.text, font: .systemFont(ofSize: 18, weight: .semibold))
            case .paragraph:
                append(block.text)
            case .list:
                if !block.text.isEmpty { append(block.text + "\n", font: .systemFont(ofSize: 14, weight: .semibold)) }
                append(block.items.map { "• " + $0 }.joined(separator: "\n"))
            case .table:
                if !block.text.isEmpty { append(block.text + "\n", font: .systemFont(ofSize: 14, weight: .semibold)) }
                for (index, row) in block.rows.enumerated() {
                    if index > 0 { append("\n\n") }
                    append("\(index + 1). ")
                    append(zip(block.headers, row).map { "\($0)：\($1)" }.joined(separator: "\n   "))
                }
                if block.rows.isEmpty { append(block.headers.joined(separator: "、") + "：未列出具体事项。") }
            }
            for id in block.sourceIDs {
                guard let source = available[id] else { continue }
                if numbers[id] == nil {
                    orderedSources.append(source)
                    numbers[id] = orderedSources.count
                }
            }
            append("\n\n")
        }
        text = output
        sources = orderedSources
    }

    func source(for link: Any) -> MinutesSource? {
        guard let url = link as? URL, url.scheme == "minutes-source", url.host == "citation",
              url.query == nil, url.fragment == nil, url.user == nil, url.password == nil,
              let number = Int(url.lastPathComponent), number > 0, number <= sources.count,
              url.path == "/\(number)" else { return nil }
        return sources[number - 1]
    }
}

struct MinutesTextView: NSViewRepresentable {
    let content: NSAttributedString
    var onLink: (Any) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(onLink: onLink) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let text = PlainCopyTextView(frame: .zero)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.importsGraphics = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 8, height: 12)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        text.delegate = context.coordinator
        text.setAccessibilityIdentifier("minutes.readableText")
        text.setAccessibilityLabel("会议纪要，可选择文字并复制")
        text.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .underlineStyle: NSUnderlineStyle.single.rawValue]
        scroll.documentView = text
        text.textStorage?.setAttributedString(content)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.onLink = onLink
        guard let text = scroll.documentView as? NSTextView,
              text.textStorage?.isEqual(to: content) != true else { return }
        let selection = text.selectedRange()
        let visibleOrigin = scroll.contentView.bounds.origin
        text.textStorage?.setAttributedString(content)
        if NSMaxRange(selection) <= content.length { text.setSelectedRange(selection) }
        scroll.contentView.scroll(to: visibleOrigin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onLink: (Any) -> Void
        init(onLink: @escaping (Any) -> Void) { self.onLink = onLink }
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            onLink(link)
            return true
        }
    }
}

private final class PlainCopyTextView: NSTextView {
    override func copy(_ sender: Any?) {
        let selected = selectedRange()
        guard selected.length > 0, NSMaxRange(selected) <= (string as NSString).length else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString((string as NSString).substring(with: selected), forType: .string)
    }
}
