import Foundation

nonisolated enum MinutesDocumentField: String, Sendable {
    case json, blocks, kind, semantic, text, items, headers, rows, sourceIDs
}

nonisolated enum MinutesDocumentDecoder {
    static func decode(_ text: String) throws -> MinutesDocument {
        guard text.utf8.count <= 256_000 else { throw MinutesError.invalidDocument }
        var json = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only unwrap a complete enclosing code fence; never extract or repair partial JSON.
        if json.hasPrefix("```json\n") || json.hasPrefix("```\n") || json.hasPrefix("```json\r\n") || json.hasPrefix("```\r\n") {
            guard json.hasSuffix("```"), let lineEnd = json.firstIndex(of: "\n") else {
                throw MinutesError.documentStructure(block: 0, field: .json)
            }
            json = String(json[json.index(after: lineEnd)...].dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              var root = object as? [String: Any] else { throw MinutesError.documentStructure(block: 0, field: .json) }
        guard var blocks = root["blocks"] as? [[String: Any]], !blocks.isEmpty, blocks.count <= 150 else {
            throw MinutesError.documentStructure(block: 0, field: .blocks)
        }
        for index in blocks.indices {
            var block = blocks[index]
            func fail(_ field: MinutesDocumentField) -> MinutesError { .documentStructure(block: index + 1, field: field) }
            guard let rawKind = block["kind"] as? String, let kind = MinutesBlockKind(rawValue: rawKind) else { throw fail(.kind) }
            guard let semantic = block["semantic"] as? String, MinutesSemantic(rawValue: semantic) != nil else { throw fail(.semantic) }
            guard block["sourceIDs"] is [String] else { throw fail(.sourceIDs) }
            let unused: [String]
            switch kind {
            case .heading, .paragraph: unused = ["items", "headers", "rows"]
            case .list: unused = ["headers", "rows"]
            case .table: unused = ["items"]
            }
            for field in unused where block[field] == nil || block[field] is NSNull { block[field] = [Any]() }
            if (kind == .list || kind == .table), block["text"] == nil || block["text"] is NSNull { block["text"] = "" }
            guard block["text"] is String else { throw fail(.text) }
            guard block["items"] is [String] else { throw fail(.items) }
            guard block["headers"] is [String] else { throw fail(.headers) }
            guard block["rows"] is [[String]] else { throw fail(.rows) }
            blocks[index] = block
        }
        root["blocks"] = blocks
        do { return try JSONDecoder().decode(MinutesDocument.self, from: JSONSerialization.data(withJSONObject: root)) }
        catch { throw MinutesError.documentStructure(block: 0, field: .json) }
    }
}
