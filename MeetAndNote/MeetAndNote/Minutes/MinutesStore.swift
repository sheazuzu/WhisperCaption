import Foundation

@MainActor
final class MinutesStore {
    let history: ChatHistoryStore
    let preferencesDirectory: URL
    private let limit = 2 * 1_024 * 1_024

    init(history: ChatHistoryStore, preferencesDirectory: URL? = nil) {
        self.history = history
        self.preferencesDirectory = preferencesDirectory ?? history.directory.appendingPathComponent(".minutes-preferences", isDirectory: true)
    }

    func loadInput(sessionID: String) throws -> MinutesConfiguration? {
        let token = try history.minutesSessionToken(id: sessionID)
        let value: MinutesConfiguration? = try read(try history.sideFileURL(named: "minutes-input.json", token: token))
        try value?.validate()
        return value
    }

    func saveInput(_ input: MinutesConfiguration, sessionID: String, createdAt: Date, token: MinutesSessionToken? = nil) throws {
        try input.validate()
        let identity = try token ?? history.generationToken(sessionID: sessionID, createdAt: createdAt)
        guard identity.id == sessionID, floor(identity.createdAt.timeIntervalSince1970) == floor(createdAt.timeIntervalSince1970) else { throw MinutesError.missingSession }
        _ = try loadInput(sessionID: sessionID)
        try history.commitSideFile(encode(input), named: "minutes-input.json", token: identity)
    }

    func loadMinutes(sessionID: String) throws -> MeetingMinutes? {
        let token = try history.minutesSessionToken(id: sessionID)
        let value: MeetingMinutes? = try read(try history.sideFileURL(named: "minutes.json", token: token))
        try value?.validate()
        if let value {
            guard value.sessionID == sessionID, floor(value.sessionCreatedAt.timeIntervalSince1970) == floor(token.createdAt.timeIntervalSince1970) else { throw MinutesError.missingSession }
        }
        return value
    }

    func saveMinutes(_ minutes: MeetingMinutes, token: MinutesSessionToken? = nil) throws {
        try minutes.validate()
        let identity = try token ?? history.generationToken(sessionID: minutes.sessionID, createdAt: minutes.sessionCreatedAt)
        guard identity.id == minutes.sessionID else { throw MinutesError.missingSession }
        _ = try loadMinutes(sessionID: minutes.sessionID)
        try history.commitSideFile(encode(minutes), named: "minutes.json", token: identity)
    }

    func deleteMinutes(sessionID: String) throws {
        let token = try history.minutesSessionToken(id: sessionID)
        try history.removeSideFile(named: "minutes.json", token: token)
    }

    func loadDefaults() throws -> MinutesDefaults? {
        let value: MinutesDefaults? = try read(preferenceURL("minutes-defaults.json"))
        if let value {
            guard value.schemaVersion == 1 else { throw MinutesError.unsupportedVersion }
            var configuration = MinutesConfiguration()
            configuration.formatTemplate = value.formatTemplate
            configuration.additionalPrompt = value.additionalPrompt
            try configuration.validate()
        }
        return value
    }

    func saveDefaults(_ value: MinutesDefaults) throws {
        guard value.schemaVersion == 1 else { throw MinutesError.unsupportedVersion }
        var configuration = MinutesConfiguration()
        configuration.formatTemplate = value.formatTemplate
        configuration.additionalPrompt = value.additionalPrompt
        try configuration.validate()
        _ = try loadDefaults()
        try writePreference(encode(value), name: "minutes-defaults.json")
    }

    func loadProviderPreferences() throws -> [String: String] {
        let value: ProviderPreferences? = try read(preferenceURL("minutes-provider-preferences.json"))
        guard let value else { return [:] }
        guard value.schemaVersion == 1 else { throw MinutesError.unsupportedVersion }
        try validatePreferences(value.values)
        return value.values
    }

    func saveProviderPreferences(_ values: [String: String]) throws {
        try validatePreferences(values)
        _ = try loadProviderPreferences()
        try writePreference(encode(ProviderPreferences(values: values)), name: "minutes-provider-preferences.json")
    }

    private struct ProviderPreferences: Codable {
        var schemaVersion = 1
        let values: [String: String]
    }

    private func validatePreferences(_ values: [String: String]) throws {
        let allowed = Set(["selectedProvider", "deepseek", "openai", "openrouter"])
        guard Set(values.keys).isSubset(of: allowed), values.values.allSatisfy({ $0.utf8.count <= 200 }) else { throw MinutesError.invalidInput("模型偏好无效。") }
    }

    private func preferenceURL(_ name: String) throws -> URL {
        let url = preferencesDirectory.appendingPathComponent(name)
        try ChatHistoryStore.validateStoragePath(url)
        return url
    }

    private func writePreference(_ data: Data, name: String) throws {
        let url = try preferenceURL(name)
        do {
            try FileManager.default.createDirectory(at: preferencesDirectory, withIntermediateDirectories: true)
            try ChatHistoryStore.validateStoragePath(url)
            try data.write(to: url, options: .atomic)
        } catch let error as MinutesError { throw error }
        catch { throw MinutesError.storageFailure }
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(value)
            guard data.count <= limit else { throw MinutesError.budgetExceeded }
            return data
        } catch let error as MinutesError { throw error }
        catch { throw MinutesError.storageFailure }
    }

    private func read<T: Decodable>(_ url: URL) throws -> T? {
        try ChatHistoryStore.validateStoragePath(url)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber, size.intValue <= limit else { throw MinutesError.storageFailure }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw MinutesError.storageFailure }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(T.self, from: data)
        } catch let error as MinutesError { throw error }
        catch { throw MinutesError.storageFailure }
    }
}
