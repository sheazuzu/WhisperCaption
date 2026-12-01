import Foundation
import Security

/// Tiny wrapper around the `Security` framework for storing one secret
/// per account name in the user's login keychain. We use it for cloud
/// engine API keys (Deepgram, ElevenLabs) — keeping them out of
/// UserDefaults (which is effectively plaintext on disk).
nonisolated enum KeychainStore {

    private static let service = "com.sheazuzu.MeetAndNote"

    /// Returns the stored secret for `account`, or empty string if absent.
    /// Empty string is the natural "not set" value because the Settings UI
    /// binds directly to a String (not an Optional) for SecureField input.
    static func read(account: String) -> String {
        var query: [String: Any] = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8)
        else { return "" }
        return value
    }

    /// Writes `value` for `account`. Empty string deletes the entry.
    static func write(_ value: String, account: String) {
        _ = save(value, account: account)
    }

    static func save(_ value: String, account: String) -> Bool {
        let query = baseQuery(account: account)
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(value.utf8)
        let attributes: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func delete(account: String) {
        let query = baseQuery(account: account)
        SecItemDelete(query as CFDictionary)
    }

    private static func baseQuery(account: String) -> [String: Any] {
        return [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
