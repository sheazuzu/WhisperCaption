import Foundation

nonisolated enum MinutesCredentials {
    static let didChange = Notification.Name("meetandnote.minutesCredentialsChanged")

    static func account(for provider: MinutesProvider) -> String {
        "minutes-\(provider.rawValue)-api-key"
    }

    static func resolve(_ provider: MinutesProvider,
                        environment: [String: String] = ProcessInfo.processInfo.environment,
                        storedKey: (MinutesProvider) -> String = { KeychainStore.read(account: account(for: $0)) }) -> String {
        let saved = storedKey(provider)
        let value = saved.trimmingCharacters(in: .whitespaces).isEmpty
            ? (environment[provider.keyEnvironmentVariable] ?? "") : saved
        return normalizedKey(value) ?? ""
    }

    static func normalizedKey(_ value: String) -> String? {
        guard value.utf8.count <= 8_192,
              value.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) }) else { return nil }
        let key = value.trimmingCharacters(in: .whitespaces)
        guard key.unicodeScalars.allSatisfy({ (0x21...0x7E).contains($0.value) }) else { return nil }
        return key
    }

    static func save(_ value: String, for provider: MinutesProvider) throws {
        guard let key = normalizedKey(value) else {
            throw MinutesError.invalidInput("API Key 只能包含可打印的 ASCII 字符，不能包含换行、内部空白或超过 8 KB。")
        }
        guard KeychainStore.save(key, account: account(for: provider)) else {
            throw MinutesError.storageFailure
        }
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
