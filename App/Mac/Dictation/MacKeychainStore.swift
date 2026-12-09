#if os(macOS)
import AfterwordCore
import Foundation
import Security

/// Keychain storage for BYOK dictation cleanup credentials (Google Gemini, Anthropic Claude,
/// and OpenAI API keys).
///
/// Keys are NEVER stored in `UserDefaults`, `MacDictationPreferences`, logs, or CloudKit.
/// `synchronizable` defaults to `false` (local Mac Keychain only); users can opt into iCloud
/// Keychain sync (`kSecAttrSynchronizable = true`) from Settings → Dictation.
enum MacKeychainStore {
    private static let service = "com.kmedved.afterword.dictation"

    static func loadAPIKey(for provider: DictationCloudProvider) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.keychainAccount,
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

    static func hasAPIKey(for provider: DictationCloudProvider) -> Bool {
        loadAPIKey(for: provider) != nil
    }

    static func configuredProviders() -> Set<DictationCloudProvider> {
        Set(DictationCloudProvider.allCases.filter { hasAPIKey(for: $0) })
    }

    @discardableResult
    static func saveAPIKey(_ rawKey: String, for provider: DictationCloudProvider, synchronizable: Bool) -> Bool {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        deleteAPIKey(for: provider)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return true }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.keychainAccount,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: data,
        ]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        return status == errSecSuccess
    }

    static func deleteAPIKey(for provider: DictationCloudProvider) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.keychainAccount,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // Compatibility shims for existing Anthropic callers.
    static func loadAnthropicAPIKey() -> String? { loadAPIKey(for: .anthropic) }
    static func hasAnthropicAPIKey() -> Bool { hasAPIKey(for: .anthropic) }
    @discardableResult
    static func saveAnthropicAPIKey(_ rawKey: String, synchronizable: Bool) -> Bool {
        saveAPIKey(rawKey, for: .anthropic, synchronizable: synchronizable)
    }
    static func deleteAnthropicAPIKey() { deleteAPIKey(for: .anthropic) }
}
#endif
