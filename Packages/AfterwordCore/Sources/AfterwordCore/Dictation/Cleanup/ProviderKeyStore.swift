import Foundation
import Security

/// The user's own Google, Anthropic and OpenAI keys, in the Keychain: one service for the Mac app, the iPhone app and its
/// keyboard, so a key synced through iCloud Keychain works on each. On the iPhone they sit in the access group the app and
/// the keyboard share. Never in `UserDefaults`, App Group files, preferences, logs or CloudKit.
///
/// A provider's keys are asked in order (`CloudCleanupFailureStore.rotate`). Each has an item of its own: the first under the
/// account a single key always had, so older keys and older builds still work, and the backups under `-2`, `-3` and so on.
///
/// On a Mac any call can wait on a Keychain prompt except `readAll`, so the Mac app calls these only through
/// `MacKeychainKeyCache` (CBT-92).
public enum ProviderKeyStore {
    /// Keys kept for a provider at most.
    public static let maxKeys = 5

    /// A provider's keys by place in its order.
    public struct Slots: Equatable, Sendable {
        /// iCloud Keychain's.
        public var synced: [Int: String]
        /// This device's own: on a Mac the login keychain's, whose reads can prompt.
        public var local: [Int: String]

        public init(synced: [Int: String] = [:], local: [Int: String] = [:]) {
            self.synced = synced
            self.local = local
        }

        /// In order, each once. A synced key wins over a local one in its place: that's how a key replaced on another
        /// device arrives here.
        public func keys(for provider: DictationCloudProvider) -> [CloudAPIKey] {
            var seen = Set<String>()
            return (0..<maxKeys).compactMap { synced[$0] ?? local[$0] }
                .filter { seen.insert($0).inserted }
                .map { CloudAPIKey($0, for: provider) }
        }
    }

    // MARK: Reading

    /// Every key in the keychain iCloud syncs, in one query (about 2 ms). On a Mac that's the Data Protection Keychain,
    /// which never prompts. Nil when it can't be read now.
    public static func readAll() -> [DictationCloudProvider: Slots]? {
        var query = item(account: nil, dataProtection: true)
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        var result: AnyObject?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess: return slots(in: result as? [[String: Any]] ?? [])
        case errSecItemNotFound: return [:]
        default: return nil
        }
    }

    static func slots(in items: [[String: Any]]) -> [DictationCloudProvider: Slots] {
        var all: [DictationCloudProvider: Slots] = [:]
        for provider in DictationCloudProvider.allCases {
            for slot in 0..<maxKeys {
                for item in items where item[kSecAttrAccount as String] as? String == account(provider, slot) {
                    guard let key = text(item[kSecValueData as String]) else { continue }
                    if item[kSecAttrSynchronizable as String] as? Bool == true {
                        all[provider, default: Slots()].synced[slot] = key
                    } else {
                        all[provider, default: Slots()].local[slot] = key
                    }
                }
            }
        }
        return all
    }

    /// Every provider with a key, and its keys in order.
    public static func allKeys() -> [DictationCloudProvider: [CloudAPIKey]] {
        (readAll() ?? [:]).reduce(into: [:]) { $0[$1.key] = $1.value.keys(for: $1.key) }
    }

    /// `provider`'s keys in order; none when there are none or they can't be read now.
    public static func keys(for provider: DictationCloudProvider) -> [CloudAPIKey] {
        read(provider).keys(for: provider)
    }

    #if os(macOS)
    /// The login keychain's keys for the places `known` has no synced one for. A read that fails (a prompt denied or
    /// cancelled, a locked keychain) says nothing about whether there's a key, so it keeps what `known` had.
    public static func readLocal(_ provider: DictationCloudProvider, known: Slots) -> [Int: String] {
        var local = known.local
        for slot in 0..<maxKeys {
            guard known.synced[slot] == nil else {
                local[slot] = nil
                continue
            }
            var query = item(account: account(provider, slot), dataProtection: false)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            switch SecItemCopyMatching(query as CFDictionary, &result) {
            case errSecSuccess: local[slot] = text(result)
            case errSecItemNotFound: local[slot] = nil
            default: break
            }
        }
        return local
    }
    #endif

    private static func read(_ provider: DictationCloudProvider, known: Slots = Slots()) -> Slots {
        var slots = known
        if let all = readAll() { slots = Slots(synced: all[provider]?.synced ?? [:], local: all[provider]?.local ?? [:]) }
        #if os(macOS)
        slots.local = readLocal(provider, known: Slots(synced: slots.synced, local: known.local))
        #endif
        return slots
    }

    private static func text(_ data: Any?) -> String? {
        let key = (data as? Data).flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
        return key?.isEmpty == false ? key : nil
    }

    // MARK: Writing

    /// Makes `edit` to `provider`'s keys (nil: saves them again as they are) and returns what the Keychain then holds.
    /// `synchronizable` also keeps them in iCloud Keychain, or on this device alone when they can't be (a Mac build signed
    /// without a keychain access group). `known`: a Mac's last reads, so editing doesn't read the login keychain first.
    @discardableResult
    public static func save(
        _ edit: ProviderKeyEdit?, for provider: DictationCloudProvider, known: Slots = Slots(), synchronizable: Bool
    ) -> Slots {
        var current = known
        if let all = readAll() {
            current.synced = all[provider]?.synced ?? [:]
            #if os(iOS)
            current.local = all[provider]?.local ?? [:]
            #endif
        }
        let keys = current.keys(for: provider).map(\.value)
        write(edit?.applied(to: keys) ?? keys, for: provider, over: current, synchronizable: synchronizable)
        return read(provider, known: current)
    }

    #if os(iOS)
    /// Puts keys saved while sync was off by default into iCloud Keychain. iOS never asks before an app reads its own
    /// keys; a Mac can, so there only a key saved (or the switch turned) in Settings syncs.
    public static func syncSavedKeys() {
        for (provider, slots) in readAll() ?? [:] where slots.local.keys.contains(where: { slots.synced[$0] == nil }) {
            write(slots.keys(for: provider).map(\.value), for: provider, over: slots, synchronizable: true)
        }
    }
    #endif

    /// Rewrites only the places that change, first to last, and stops at a write that fails: a key moving up is saved in
    /// its new place before its old one goes.
    private static func write(
        _ keys: [String], for provider: DictationCloudProvider, over current: Slots, synchronizable: Bool
    ) {
        for slot in 0..<maxKeys {
            let account = account(provider, slot)
            let (synced, local) = (current.synced[slot], current.local[slot])
            guard slot < keys.count else {
                if synced != nil || local != nil { delete(account) }
                continue
            }
            let isInPlace = synchronizable ? synced == keys[slot] && local == nil : local == keys[slot] && synced == nil
            guard isInPlace || write(keys[slot], account: account, synchronizable: synchronizable) else { return }
        }
    }

    private static func write(_ key: String, account: String, synchronizable: Bool) -> Bool {
        delete(account)
        #if os(macOS)
        if synchronizable {
            var synced = item(account: account, dataProtection: true)
            synced[kSecAttrSynchronizable as String] = true
            synced[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            synced[kSecValueData as String] = Data(key.utf8)
            if SecItemAdd(synced as CFDictionary, nil) == errSecSuccess { return true }
        }
        #endif
        var attributes = item(account: account, dataProtection: false)
        attributes[kSecAttrSynchronizable as String] = synchronizable
        // Dictations also run in the background and right after an unlock.
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        attributes[kSecValueData as String] = Data(key.utf8)
        if SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess { return true }
        guard synchronizable else { return false }
        attributes[kSecAttrSynchronizable as String] = false
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    private static func delete(_ account: String) {
        #if os(macOS)
        SecItemDelete(item(account: account, dataProtection: true) as CFDictionary)
        #endif
        SecItemDelete(item(account: account, dataProtection: false) as CFDictionary)
    }

    static func account(_ provider: DictationCloudProvider, _ slot: Int) -> String {
        slot == 0 ? provider.keychainAccount : "\(provider.keychainAccount)-\(slot + 1)"
    }

    /// The item for `account` (nil: every one), synced or not.
    private static func item(account: String?, dataProtection: Bool) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.kmedved.afterword.dictation",
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        attributes[kSecAttrAccount as String] = account
        #if os(macOS)
        if dataProtection {
            attributes[kSecUseDataProtectionKeychain as String] = true
        }
        #endif
        return attributes
    }
}
