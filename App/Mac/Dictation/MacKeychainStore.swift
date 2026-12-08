#if os(macOS)
import Foundation
import Security

/// Keychain storage for BYOK dictation cleanup credentials (Anthropic API key).
///
/// Keys are NEVER stored in `UserDefaults`, `MacDictationPreferences`, logs, or CloudKit.
/// `synchronizable` defaults to `false` (local Mac Keychain only); users can opt into iCloud
/// Keychain sync (`kSecAttrSynchronizable = true`) from Settings → Dictation.
enum MacKeychainStore {
    private static let service = "com.kmedved.afterword.dictation"
    private static let anthropicAccount = "anthropic-api-key"

    static func loadAnthropicAPIKey() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: anthropicAccount,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (key?.isEmpty == false) ? key : nil
    }

    static func hasAnthropicAPIKey() -> Bool {
        loadAnthropicAPIKey() != nil
    }

    @discardableResult
    static func saveAnthropicAPIKey(_ rawKey: String, synchronizable: Bool) -> Bool {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        deleteAnthropicAPIKey()
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return true }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: anthropicAccount,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: data,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        return status == errSecSuccess
    }

    static func deleteAnthropicAPIKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: anthropicAccount,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
#endif
