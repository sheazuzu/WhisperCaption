import Foundation

nonisolated enum MinutesBlockKind: String, Codable, Sendable { case heading, paragraph, list, table }
nonisolated enum MinutesSemantic: String, Codable, Sendable { case discussion, decision, action, background, uncertain }

nonisolated struct MinutesBlock: Codable, Equatable, Sendable {
    let kind: MinutesBlockKind
    let semantic: MinutesSemantic
    let text: String
    let items: [String]
    let headers: [String]
    let rows: [[String]]
    let sourceIDs: [String]

    var isSectionLabel: Bool {
        guard kind == .heading else { return false }
        let label = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["明确决策", "已确认决策", "会议决策", "决策", "行动项", "待办事项",
                "decisions", "confirmed decisions", "action items", "next steps"].contains(label)
    }
}

nonisolated struct MinutesDocument: Codable, Equatable, Sendable {
    let blocks: [MinutesBlock]

    func normalizingCitations(sources: [MinutesSource]) throws -> MinutesDocument {
        guard sources.count <= 10_000, blocks.count <= 150 else { throw MinutesError.invalidDocument }
        var canonicalIDs: [UUID: String] = [:]
        for source in sources {
            guard let uuid = UUID(uuidString: source.id), canonicalIDs[uuid] == nil else {
                throw MinutesError.invalidResponse
            }
            canonicalIDs[uuid] = source.id
        }
        let normalized = try blocks.enumerated().map { index, block in
            guard block.sourceIDs.count <= 100 else { throw MinutesError.invalidDocument }
            var seen = Set<String>()
            var ids: [String] = []
            var unknownCount = 0
            for original in block.sourceIDs {
                let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let uuid = UUID(uuidString: trimmed), let canonical = canonicalIDs[uuid] else {
                    unknownCount += 1
                    continue
                }
                if seen.insert(canonical).inserted { ids.append(canonical) }
            }
            guard unknownCount == 0 else {
                throw MinutesError.unknownCitation(block: index + 1, count: unknownCount)
            }
            return MinutesBlock(kind: block.kind, semantic: block.semantic, text: block.text,
                                items: block.items, headers: block.headers, rows: block.rows, sourceIDs: ids)
        }
        let document = MinutesDocument(blocks: normalized)
        try document.validated(sources: sources)
        return document
    }

    func validated(sources: [MinutesSource]) throws {
        guard !blocks.isEmpty, blocks.count <= 150, sources.count <= 10_000,
              Set(sources.map(\.id)).count == sources.count else { throw MinutesError.invalidResponse }
        let available = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        var total = 0
        for (index, block) in blocks.enumerated() {
            guard block.items.count <= 100, block.headers.count <= 12, block.rows.count <= 100,
                  block.sourceIDs.count <= 100 else { throw MinutesError.invalidDocument }
            guard Set(block.sourceIDs).count == block.sourceIDs.count,
                  block.sourceIDs.allSatisfy({ available[$0] != nil }) else {
                throw MinutesError.invalidCitation(block: index + 1)
            }
            if (block.semantic == .decision || block.semantic == .action) && !block.isSectionLabel {
                guard block.sourceIDs.contains(where: { available[$0]?.isFinal == true }) else {
                    throw MinutesError.missingFinalEvidence(block: index + 1)
                }
            }
            func malformed(_ field: MinutesDocumentField) -> MinutesError { .documentStructure(block: index + 1, field: field) }
            switch block.kind {
            case .heading, .paragraph:
                guard !block.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw malformed(.text) }
                guard block.items.isEmpty else { throw malformed(.items) }
                guard block.headers.isEmpty else { throw malformed(.headers) }
                guard block.rows.isEmpty else { throw malformed(.rows) }
            case .list:
                guard !block.items.isEmpty else { throw malformed(.items) }
                guard block.headers.isEmpty else { throw malformed(.headers) }
                guard block.rows.isEmpty else { throw malformed(.rows) }
            case .table:
                guard !block.headers.isEmpty else { throw malformed(.headers) }
                guard block.items.isEmpty else { throw malformed(.items) }
                guard block.rows.allSatisfy({ $0.count == block.headers.count }) else { throw malformed(.rows) }
            }
            for text in [block.text] + block.items + block.headers + block.rows.flatMap({ $0 }) {
                guard text.utf8.count <= 16_000, !text.contains("\0") else { throw MinutesError.invalidDocument }
                total += text.utf8.count
            }
        }
        guard total <= 128_000 else { throw MinutesError.invalidDocument }
    }
}

nonisolated struct MeetingMinutes: Codable, Equatable, Sendable {
    var schemaVersion = 1
    let sessionID: String
    let sessionCreatedAt: Date
    let generatedAt: Date
    let providerID: String
    let requestedModel: String
    let actualModels: [String]
    let inputFingerprint: String
    let configuration: MinutesConfiguration
    let document: MinutesDocument
    let sources: [MinutesSource]
    var promptVersion = 1

    func validate() throws {
        guard schemaVersion == 1, promptVersion == 1 else { throw MinutesError.unsupportedVersion }
        guard ChatHistoryStore.isSafeSessionID(sessionID), sessionCreatedAt.timeIntervalSince1970.isFinite,
              generatedAt.timeIntervalSince1970.isFinite, ["deepseek", "openai", "openrouter"].contains(providerID),
              !requestedModel.isEmpty, requestedModel.utf8.count <= 200,
              !actualModels.isEmpty, actualModels.count <= 32,
              actualModels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 200 }),
              inputFingerprint.count == 64, inputFingerprint.allSatisfy(\.isHexDigit) else { throw MinutesError.invalidResponse }
        try configuration.validate()
        try document.validated(sources: sources)
        for source in sources { try source.validate() }
        guard sources.reduce(0, { $0 + $1.text.utf8.count }) <= 512 * 1_024 else { throw MinutesError.invalidResponse }
    }
}
