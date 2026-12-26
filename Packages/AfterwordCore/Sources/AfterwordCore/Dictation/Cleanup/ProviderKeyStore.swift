import Foundation
import Security

/// The user's own Google, Anthropic and OpenAI keys, in the Keychain: one service and one account per
/// provider for the Mac app, the iPhone app and its keyboard, so a key synced through iCloud Keychain works
/// on each. On the iPhone they sit in the access group the app and the keyboard share. Never in
/// `UserDefaults`, App Group files, preferences, logs or CloudKit.
///
/// On a Mac any call can wait on a Keychain prompt, so the Mac app calls these only through
/// `MacKeychainKeyCache` (CBT-92).
public enum ProviderKeyStore {
    public enum Read: Sendable {
        case found(String)
        /// No item (`errSecItemNotFound`), or an empty one.
        case missing
        /// The read failed: a prompt denied or cancelled, a locked keychain. Says nothing about
        /// whether a key exists.
        case unavailable
    }

    public static func readAPIKey(for provider: DictationCloudProvider) -> Read {
        #if os(macOS)
        // Check the Data Protection Keychain first (where iCloud Keychain-synced items live on
        // macOS without legacy login-keychain ACL prompts), then fall back to the legacy keychain.
        if case .found(let key) = readKey(query: item(for: provider, dataProtection: true)) {
            return .found(key)
        }
        return readKey(query: item(for: provider, dataProtection: false))
        #else
        return readKey(query: item(for: provider, dataProtection: false))
        #endif
    }

    #if os(macOS)
    /// Reads only the Data Protection Keychain (where iCloud Keychain-synced items land on macOS),
    /// never touching the legacy login keychain so background checks can never pop an ACL prompt.
    public static func readSyncedAPIKey(for provider: DictationCloudProvider) -> Read {
        readKey(query: item(for: provider, dataProtection: true))
    }
    #endif

    private static func readKey(query base: [String: Any]) -> Read {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            let key = (result as? Data).flatMap { String(data: $0, encoding: .utf8) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let key, !key.isEmpty else { return .missing }
            return .found(key)
        case errSecItemNotFound:
            return .missing
        default:
            return .unavailable
        }
    }

    /// The key, or nil when there's none or it can't be read now.
    public static func loadAPIKey(for provider: DictationCloudProvider) -> String? {
        guard case .found(let key) = readAPIKey(for: provider) else { return nil }
        return key
    }

    public static func configuredProviders() -> Set<DictationCloudProvider> {
        Set(DictationCloudProvider.allCases.filter { loadAPIKey(for: $0) != nil })
    }

    /// Replaces the key; an empty one only removes it. `synchronizable` also keeps it in iCloud Keychain, or on this
    /// device alone when it can't be (a Mac build signed without a keychain access group).
    @discardableResult
    public static func saveAPIKey(_ rawKey: String, for provider: DictationCloudProvider, synchronizable: Bool) -> Bool {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        deleteAPIKey(for: provider)
        guard !key.isEmpty else { return true }
        #if os(macOS)
        if synchronizable {
            var synced = item(for: provider, dataProtection: true)
            synced[kSecAttrSynchronizable as String] = true
            synced[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            synced[kSecValueData as String] = Data(key.utf8)
            if SecItemAdd(synced as CFDictionary, nil) == errSecSuccess { return true }
        }
        #endif
        var attributes = item(for: provider, dataProtection: false)
        attributes[kSecAttrSynchronizable as String] = synchronizable
        // Dictations also run in the background and right after an unlock.
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        attributes[kSecValueData as String] = Data(key.utf8)
        if SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess { return true }
        guard synchronizable else { return false }
        attributes[kSecAttrSynchronizable as String] = false
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    #if os(iOS)
    /// Puts keys saved while sync was off by default into iCloud Keychain. iOS never asks before an app reads its own
    /// keys; a Mac can, so there only a key saved (or the switch turned) in Settings syncs.
    public static func syncSavedKeys() {
        for provider in DictationCloudProvider.allCases {
            var synced = item(for: provider, dataProtection: false)
            synced[kSecAttrSynchronizable as String] = true
            guard SecItemCopyMatching(synced as CFDictionary, nil) == errSecItemNotFound,
                  let key = loadAPIKey(for: provider) else { continue }
            saveAPIKey(key, for: provider, synchronizable: true)
        }
    }
    #endif

    public static func deleteAPIKey(for provider: DictationCloudProvider) {
        #if os(macOS)
        SecItemDelete(item(for: provider, dataProtection: true) as CFDictionary)
        #endif
        SecItemDelete(item(for: provider, dataProtection: false) as CFDictionary)
    }

    /// `provider`'s item, synced or not.
    private static func item(for provider: DictationCloudProvider, dataProtection: Bool) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.kmedved.afterword.dictation",
            kSecAttrAccount as String: provider.keychainAccount,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        #if os(macOS)
        if dataProtection {
            attributes[kSecUseDataProtectionKeychain as String] = true
        }
        #endif
        return attributes
    }
}
