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
    /// The most distinct keys offered for a provider.
    public static let maxKeys = 5

    enum Storage: CaseIterable {
        case synced, protectedLocal, local

        var synchronizable: Bool { self == .synced }
        var dataProtection: Bool { self != .local }
    }

    /// Each storage can have its own item at the same account. Slot zero is the original account.
    public struct Slots: Equatable, Sendable {
        public var synced: [Int: String]
        /// Non-syncing items in the Mac's Data Protection Keychain.
        public var protectedLocal: [Int: String]
        /// On Mac, the login keychain. On iPhone, non-syncing items.
        public var local: [Int: String]

        public init(synced: [Int: String] = [:], protectedLocal: [Int: String] = [:], local: [Int: String] = [:]) {
            self.synced = synced
            self.protectedLocal = protectedLocal
            self.local = local
        }

        subscript(_ storage: Storage) -> [Int: String] {
            get {
                switch storage {
                case .synced: synced
                case .protectedLocal: protectedLocal
                case .local: local
                }
            }
            set {
                switch storage {
                case .synced: synced = newValue
                case .protectedLocal: protectedLocal = newValue
                case .local: local = newValue
                }
            }
        }

        var orderedKeys: [String] {
            var seen = Set<String>()
            return Storage.allCases.flatMap { self[$0].sorted { $0.key < $1.key }.map(\.value) }
                .filter { seen.insert($0).inserted }
        }

        public func keys(for provider: DictationCloudProvider) -> [CloudAPIKey] {
            orderedKeys.prefix(maxKeys).map { CloudAPIKey($0, for: provider) }
        }

        func hasHigherPriorityKeys(than storage: Storage) -> Bool {
            Storage.allCases.prefix(while: { $0 != storage }).contains { !self[$0].isEmpty }
        }

        mutating func append(_ key: String, to storage: Storage, reservePrimary: Bool = true) -> Bool {
            let slots = self[storage]
            let next = (slots.keys.max() ?? -1) + 1
            let first = reservePrimary && hasHigherPriorityKeys(than: storage) ? 1 : 0
            let available = (first..<maxKeys).filter { slots[$0] == nil }
            guard let slot = available.first(where: { $0 >= next }) ?? available.first else { return false }
            self[storage][slot] = key
            return true
        }

        mutating func remove(_ key: String, from storage: Storage) {
            let slots = self[storage]
            guard slots.values.contains(key) else { return }
            let remaining = slots.sorted { $0.key < $1.key }.map(\.value).filter { $0 != key }
            self[storage] = Dictionary(uniqueKeysWithValues: zip(slots.keys.sorted(), remaining))
        }

        mutating func keepPrimaryAccount() {
            guard let storage = Storage.allCases.first(where: { !self[$0].isEmpty }),
                  let first = self[storage].keys.min(), first != 0 else { return }
            let key = self[storage].removeValue(forKey: first)
            self[storage][0] = key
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
        case errSecSuccess:
            guard let items = result as? [[String: Any]] else { return nil }
            return slots(in: items)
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
                        #if os(macOS)
                        all[provider, default: Slots()].protectedLocal[slot] = key
                        #else
                        all[provider, default: Slots()].local[slot] = key
                        #endif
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

    /// Whether there's a key for a model cleanup may ask: `model`, or in Automatic any provider's.
    public static func hasKey(for model: CloudTextModel, isAutomatic: Bool) -> Bool {
        let keys = allKeys()
        return CloudCleanupFailover.models(primary: model, isAutomatic: isAutomatic).contains { keys[$0.provider]?.isEmpty == false }
    }

    /// `provider`'s keys in order; none when there are none or they can't be read now.
    public static func keys(for provider: DictationCloudProvider) -> [CloudAPIKey] {
        read(provider).keys(for: provider)
    }

    #if os(macOS)
    /// A missing login item clears the cache. An unreadable item keeps the last successful read.
    public static func readLocal(_ provider: DictationCloudProvider, known: Slots) -> [Int: String] {
        readLoginKeys(provider, known: known).keys
    }

    private static func readLoginKeys(
        _ provider: DictationCloudProvider, known: Slots, allowPrimaryPrompt: Bool = true
    ) -> (keys: [Int: String], complete: Bool) {
        var local = known.local
        var complete = true
        for slot in 0..<maxKeys {
            var query = item(account: account(provider, slot), dataProtection: false)
            query[kSecAttrSynchronizable as String] = false
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            // Build 516 could prompt only for the primary login item with no Data Protection primary.
            let allowPrompt = allowPrimaryPrompt && slot == 0 && known.synced[0] == nil && known.protectedLocal[0] == nil
            let status = allowPrompt
                ? SecItemCopyMatching(query as CFDictionary, &result)
                : withoutLoginKeychainPrompt { SecItemCopyMatching(query as CFDictionary, &result) }
            switch status {
            case errSecSuccess: local[slot] = text(result)
            case errSecItemNotFound: local[slot] = nil
            default: complete = false
            }
        }
        return (local, complete)
    }

    private static func withoutLoginKeychainPrompt(_ operation: () -> OSStatus) -> OSStatus {
        // The file-based keychain doesn't honor SecItem's per-query authentication UI option.
        let prompts: any LoginKeychainPrompts.Type = LoginKeychain.self
        var allowed = DarwinBoolean(false)
        let status = prompts.getAllowed(&allowed)
        guard status == errSecSuccess else { return status }
        guard allowed.boolValue else { return operation() }
        let disabled = prompts.setAllowed(false)
        guard disabled == errSecSuccess else { return disabled }
        defer { _ = prompts.setAllowed(true) }
        return operation()
    }
    #endif

    private static func read(_ provider: DictationCloudProvider) -> Slots {
        var slots = readAll()?[provider] ?? Slots()
        #if os(macOS)
        slots.local = readLocal(provider, known: slots)
        #endif
        return slots
    }

    private static func text(_ data: Any?) -> String? {
        let key = (data as? Data).flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
        return key?.isEmpty == false ? key : nil
    }

    // MARK: Writing

    /// Returns nil if the keys couldn't be read or the edit couldn't be completed.
    public static func save(
        _ edit: ProviderKeyEdit, for provider: DictationCloudProvider, synchronizable: Bool
    ) -> Slots? {
        let current = readForWrite(provider)
        guard let desired = editPlan(edit, over: current, synchronizable: synchronizable),
              let current,
              write(desired, for: provider, over: current) else { return nil }
        return desired
    }

    private static func readForWrite(_ provider: DictationCloudProvider) -> Slots? {
        guard let all = readAll() else { return nil }
        var slots = all[provider] ?? Slots()
        #if os(macOS)
        let local = readLoginKeys(provider, known: slots, allowPrimaryPrompt: false)
        guard local.complete else { return nil }
        slots.local = local.keys
        #endif
        return slots
    }

    /// Plans the edit using all stored keys, including any outside the five offered in Settings.
    static func editPlan(_ edit: ProviderKeyEdit, over current: Slots?, synchronizable: Bool) -> Slots? {
        guard let current else { return nil }
        var desired = current
        switch edit {
        case .add(let raw):
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty || desired.orderedKeys.contains(key) { return desired }
            let target: Storage = synchronizable ? .synced : .local
            guard desired.orderedKeys.count < maxKeys, desired.append(key, to: target) else { return nil }
        case .replace(let old, let raw):
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty || key == old.value { return desired }
            guard let storage = Storage.allCases.first(where: { current[$0].values.contains(old.value) }),
                  let slot = current[storage].keys.sorted().first(where: { current[storage][$0] == old.value })
            else { return nil }
            desired[storage][slot] = key
            for storage in Storage.allCases { desired.remove(old.value, from: storage) }
        case .remove(let old):
            for storage in Storage.allCases { desired.remove(old.value, from: storage) }
            if old.value == current.orderedKeys.first { desired.keepPrimaryAccount() }
        }
        return desired
    }

    #if os(iOS)
    /// When settings opens with sync enabled, migrate older keys that are still only on this iPhone.
    public static func syncSavedKeys() {
        for (provider, slots) in readAll() ?? [:] {
            guard slots.local.values.contains(where: { !slots.synced.values.contains($0) }) else { continue }
            _ = updateSynchronizable(true, for: provider)
        }
    }
    #endif

    /// Moves existing keys between storages. Keys that don't fit stay where they are.
    public static func updateSynchronizable(_ synchronizable: Bool, for provider: DictationCloudProvider) -> Slots? {
        guard let current = readForWrite(provider) else { return nil }
        var desired = current
        let target: Storage = synchronizable ? .synced : .local
        for key in current.orderedKeys {
            let destinationHasKey = Storage.allCases.contains {
                $0.synchronizable == synchronizable && desired[$0].values.contains(key)
            }
            guard destinationHasKey || desired.append(key, to: target, reservePrimary: false) else { continue }
            for storage in Storage.allCases where storage.synchronizable != synchronizable {
                desired.remove(key, from: storage)
            }
        }
        desired.keepPrimaryAccount()
        return write(desired, for: provider, over: current) ? desired : nil
    }

    private static func write(_ desired: Slots, for provider: DictationCloudProvider, over current: Slots) -> Bool {
        // Add copies to their destination first. Compaction moves keys only towards the front within one storage.
        for storage in Storage.allCases {
            for slot in 0..<maxKeys where current[storage][slot] == nil {
                guard let key = desired[storage][slot] else { continue }
                guard change(key, at: account(provider, slot), in: storage, exists: false) else { return false }
            }
        }
        for storage in Storage.allCases {
            for slot in 0..<maxKeys {
                guard let old = current[storage][slot], let key = desired[storage][slot], old != key else { continue }
                guard change(key, at: account(provider, slot), in: storage, exists: true) else { return false }
            }
        }
        for storage in Storage.allCases {
            for slot in 0..<maxKeys where current[storage][slot] != nil && desired[storage][slot] == nil {
                guard change(nil, at: account(provider, slot), in: storage, exists: true) else { return false }
            }
        }
        return true
    }

    private static func change(_ key: String?, at account: String, in storage: Storage, exists: Bool) -> Bool {
        var query = item(account: account, dataProtection: storage.dataProtection)
        query[kSecAttrSynchronizable as String] = storage.synchronizable
        let operation = {
            guard let key else { return SecItemDelete(query as CFDictionary) }
            let data = Data(key.utf8)
            if exists {
                return SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            }
            var attributes = query
            attributes[kSecValueData as String] = data
            // Dictations also run in the background and right after an unlock.
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(attributes as CFDictionary, nil)
        }
        #if os(macOS)
        let status = storage == .local ? withoutLoginKeychainPrompt(operation) : operation()
        #else
        let status = operation()
        #endif
        return status == errSecSuccess || (key == nil && status == errSecItemNotFound)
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

#if os(macOS)
/// The two deprecated calls that turn the login keychain's prompts off and on. Nothing newer does it for that keychain.
/// Called through the protocol, they don't warn; any other deprecated call still does.
private protocol LoginKeychainPrompts {
    static func getAllowed(_ allowed: inout DarwinBoolean) -> OSStatus
    static func setAllowed(_ allowed: Bool) -> OSStatus
}

private enum LoginKeychain: LoginKeychainPrompts {
    @available(macOS, deprecated: 10.10)
    static func getAllowed(_ allowed: inout DarwinBoolean) -> OSStatus { SecKeychainGetUserInteractionAllowed(&allowed) }

    @available(macOS, deprecated: 10.10)
    static func setAllowed(_ allowed: Bool) -> OSStatus { SecKeychainSetUserInteractionAllowed(allowed) }
}
#endif
