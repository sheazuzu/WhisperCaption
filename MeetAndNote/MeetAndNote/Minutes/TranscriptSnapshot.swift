import CryptoKit
import Foundation

nonisolated struct MinutesSource: Codable, Equatable, Sendable {
    let id: String
    let text: String
    let source: String
    /// 0-based diarization speaker index, nil when speaker
    /// identification is off or the engine doesn't support it. Defaulted
    /// so existing call sites (and older persisted minutes JSON, where
    /// the synthesized decoder uses decodeIfPresent) stay compatible.
    var speaker: Int? = nil
    /// Resolved display label for `speaker` at snapshot time — a
    /// user-assigned name or the default "Speaker N". nil when
    /// unattributed. Defaulted so older persisted minutes JSON still
    /// decodes.
    var speakerName: String? = nil
    let startedAt: Date
    let isFinal: Bool

    func validate() throws {
        guard UUID(uuidString: id) != nil, ["microphone", "system"].contains(source),
              startedAt.timeIntervalSince1970.isFinite, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.contains("\0"), text.utf8.count <= 512 * 1_024 else { throw MinutesError.invalidResponse }
    }
}

nonisolated struct TranscriptSnapshot: Codable, Equatable, Sendable {
    let sessionID: String
    let sessionCreatedAt: Date
    let sources: [MinutesSource]
    let configuration: MinutesConfiguration
    let fingerprint: String
    var unfinishedCount: Int { sources.filter { !$0.isFinal }.count }

    init(sessionID: String, sessionCreatedAt: Date, captions: [Caption], configuration: MinutesConfiguration,
         speakerNames: [String: String]? = nil) throws {
        try configuration.validate()
        guard ChatHistoryStore.isSafeSessionID(sessionID), sessionCreatedAt.timeIntervalSince1970.isFinite else { throw MinutesError.unsafePath }
        self.sessionID = sessionID
        self.sessionCreatedAt = Date(timeIntervalSince1970: floor(sessionCreatedAt.timeIntervalSince1970))
        var normalized = configuration
        normalized.formatTemplate = configuration.effectiveTemplate
        if let start = normalized.context.start { normalized.context.start = Date(timeIntervalSince1970: floor(start.timeIntervalSince1970)) }
        if let end = normalized.context.end { normalized.context.end = Date(timeIntervalSince1970: floor(end.timeIntervalSince1970)) }
        self.configuration = configuration
        self.sources = try captions.filter {
            $0.imageFilename == nil && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.map { caption in
            try Task.checkCancellation()
            let value = MinutesSource(id: caption.id.uuidString, text: caption.text, source: caption.source.rawValue,
                                      speaker: caption.speaker,
                                      speakerName: Caption.speakerLabel(id: caption.speaker, names: speakerNames),
                                      startedAt: Date(timeIntervalSince1970: floor(caption.startedAt.timeIntervalSince1970)), isFinal: caption.isFinal)
            try value.validate()
            return value
        }.sorted {
            $0.startedAt == $1.startedAt ? $0.id < $1.id : $0.startedAt < $1.startedAt
        }
        guard !sources.isEmpty else { throw MinutesError.invalidInput("当前会议尚无有效转写文字。") }
        guard sources.count <= 10_000, Set(sources.map(\.id)).count == sources.count,
              sources.reduce(0, { $0 + $1.text.utf8.count }) <= 512 * 1_024 else { throw MinutesError.budgetExceeded }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let material = FingerprintMaterial(sessionID: sessionID, createdAt: self.sessionCreatedAt, sources: sources, configuration: normalized)
        fingerprint = SHA256.hash(data: try encoder.encode(material)).map { String(format: "%02x", $0) }.joined()
    }

    private struct FingerprintMaterial: Encodable {
        let sessionID: String
        let createdAt: Date
        let sources: [MinutesSource]
        let configuration: MinutesConfiguration
    }
}
