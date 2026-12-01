import Foundation

nonisolated enum MinutesMarkdown {
    static func render(_ minutes: MeetingMinutes, isStale: Bool = false) throws -> String {
        try minutes.validate()

        let title = minutes.configuration.context.title.trimmingCharacters(in: .whitespacesAndNewlines)
        var sections = ["# \(escapeMarkdown(title.isEmpty ? "Meeting Minutes" : title, context: .inline))"]
        sections.append([
            "**Session:** \(escapeMarkdown(minutes.sessionID, context: .inline))",
            "**Session created:** \(formatDate(minutes.sessionCreatedAt))",
            "**Generated:** \(formatDate(minutes.generatedAt))",
            "**Provider:** \(escapeMarkdown(minutes.providerID, context: .inline))",
            "**Requested model:** \(escapeMarkdown(minutes.requestedModel, context: .inline))",
            "**Actual models:** \(minutes.actualModels.map { escapeMarkdown($0, context: .inline) }.joined(separator: ", "))"
        ].joined(separator: "  \n"))
        sections.append("**AI-generated meeting minutes.** Verify decisions, responsibilities, dates, and quoted sources against the original transcript.")
        if isStale {
            sections.append("**Out of date:** The transcript or generation settings have changed since these minutes were generated. Review or regenerate the result before relying on it.")
        }

        var referenceIDs: [String] = []
        var referenceNumbers: [String: Int] = [:]
        for block in minutes.document.blocks {
            var content: [String] = []
            switch block.kind {
            case .heading:
                content.append("## \(escapeMarkdown(block.text, context: .inline))")
            case .paragraph:
                content.append(escapeMarkdown(block.text))
            case .list:
                if !block.text.isEmpty { content.append(escapeMarkdown(block.text)) }
                content.append(block.items.map { item in
                    "- " + escapeMarkdown(item).replacingOccurrences(of: "\n", with: "\n  ")
                }.joined(separator: "\n"))
            case .table:
                if !block.text.isEmpty { content.append(escapeMarkdown(block.text)) }
                let header = tableRow(block.headers)
                let separator = "| " + block.headers.map { _ in "---" }.joined(separator: " | ") + " |"
                let rows = block.rows.map(tableRow)
                content.append(([header, separator] + rows).joined(separator: "\n"))
            }

            if block.semantic == .background {
                content.append("**Operator-provided background.** This context is not independently confirmed by the transcript.")
            }

            var blockReferences: [Int] = []
            for sourceID in block.sourceIDs {
                let number: Int
                if let existing = referenceNumbers[sourceID] {
                    number = existing
                } else {
                    referenceIDs.append(sourceID)
                    number = referenceIDs.count
                    referenceNumbers[sourceID] = number
                }
                if !blockReferences.contains(number) { blockReferences.append(number) }
            }
            if !blockReferences.isEmpty {
                content.append("**Sources:** " + blockReferences.map(String.init).joined(separator: ", "))
            }
            sections.append(content.joined(separator: "\n\n"))
        }

        if !referenceIDs.isEmpty {
            sections.append("## Quoted transcript sources")
            let sources = Dictionary(minutes.sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for (index, id) in referenceIDs.enumerated() {
                guard let source = sources[id] else { continue }
                let status = source.isFinal ? "" : " · Provisional transcript"
                let speakerTag = source.speakerName.map { " · \(escapeMarkdown($0, context: .inline))" } ?? ""
                let heading = "### Source \(index + 1) · \(escapeMarkdown(source.source, context: .inline))\(speakerTag) · \(formatDate(source.startedAt))\(status)"
                let quote = escapeMarkdown(source.text).components(separatedBy: "\n")
                    .map { "> " + $0 }.joined(separator: "\n")
                sections.append(heading + "\n\n" + quote)
            }
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    private enum TextContext {
        case text, inline, table
    }

    private static func escapeMarkdown(_ text: String, context: TextContext = .text) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
        var output = ""
        for character in normalized {
            switch character {
            case "\n":
                switch context {
                case .text: output += "\n"
                case .inline, .table: output += " "
                }
            case "\t": output += " "
            case "&": output += "&amp;"
            case "<": output += "&lt;"
            case ">": output += "&gt;"
            case ":": output += "&#58;"
            case "@": output += "&#64;"
            case "|":
                switch context {
                case .table: output += "&#124;"
                case .text, .inline: output += "\\|"
                }
            case "\\", "`", "*", "_", "{", "}", "[", "]", "(", ")", "#", "+", "-", ".", "!", "=", "~":
                output += "\\" + String(character)
            default:
                if character.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
                    output.append(character)
                }
            }
        }
        return output
    }

    private static func tableRow(_ cells: [String]) -> String {
        "| " + cells.map { escapeMarkdown($0, context: .table) }.joined(separator: " | ") + " |"
    }

    private static func formatDate(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
