#if os(macOS)
import AfterwordCore
import Foundation
import os
import Security

/// The BYOK keys as last read, kept in memory, with every Keychain call on one serial queue of its
/// own (CBT-92).
///
/// A Keychain read can wait on a prompt for as long as nobody answers it: an item another tool
/// created ("Afterword wants to use your confidential information…"), or a locked keychain. Afterword
/// used to read on the main thread, so a prompt on an unattended Mac froze push-to-talk, the T3 mic
/// socket and the menu bar until someone answered it. Now only this queue waits. The prompt still
/// appears and can still be answered; until it is, callers see the keys of the reads that finished,
/// so cloud cleanup is skipped and dictation lands with the local fallback.
final class MacKeychainKeyCache: Sendable {
    static let shared = MacKeychainKeyCache()

    private struct State {
        var keys: [DictationCloudProvider: String] = [:]
        /// A full read is waiting on the queue (not yet started). Refreshes asked for meanwhile join
        /// it, so a prompt nobody answers holds one read, never a growing pile of them.
        var refreshQueued = false
        /// Single-provider reads waiting on the queue, joined the same way.
        var singlesQueued: Set<DictationCloudProvider> = []
        /// Providers a read has settled (found or not there) since launch. A read that failed (a
        /// prompt denied or cancelled, a locked keychain) settles nothing and changes nothing.
        var read: Set<DictationCloudProvider> = []
        /// Cleared in Settings, the Keychain delete still queued (maybe behind a prompt): never
        /// offered meanwhile, whatever an earlier read finds.
        var deleting: Set<DictationCloudProvider> = []
        var onChange: (@MainActor @Sendable (Set<DictationCloudProvider>, Bool) -> Void)?
    }

    private let queue = DispatchQueue(label: "com.kmedved.afterword.keychain", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// The key from the last read that finished. Never touches the Keychain.
    func key(for provider: DictationCloudProvider) -> String? {
        state.withLockUnchecked { $0.keys[provider] }
    }

    /// Providers with a key, as of the last reads that finished. Never touches the Keychain.
    var configuredProviders: Set<DictationCloudProvider> {
        state.withLockUnchecked { Set($0.keys.keys) }
    }

    /// Called on the main actor with the providers that have a key whenever that may have changed
    /// (after a provider's read, save, delete or sync change), and whether every provider's read
    /// has settled since launch: until then the set is partial, too early to act on a missing key.
    func setOnChange(_ handler: (@MainActor @Sendable (Set<DictationCloudProvider>, Bool) -> Void)?) {
        state.withLockUnchecked { $0.onChange = handler }
    }

    /// Re-reads every provider's key on the Keychain queue. Each provider is published as soon as
    /// its own read finishes, so one stuck on a prompt doesn't hold back the others.
    func refresh() {
        let enqueue = state.withLockUnchecked { state -> Bool in
            guard !state.refreshQueued else { return false }
            state.refreshQueued = true
            return true
        }
        guard enqueue else { return }
        queue.async { [self] in
            state.withLockUnchecked { $0.refreshQueued = false }
            for provider in DictationCloudProvider.allCases {
                publish(provider, MacKeychainStore.readAPIKey(for: provider))
            }
        }
    }

    /// Re-reads one provider's key on the Keychain queue: after a cloud cleanup uses it, so a key
    /// removed outside Afterword stops being used, without re-reading (and re-prompting for) the
    /// other providers on every dictation.
    func refresh(_ provider: DictationCloudProvider) {
        let enqueue = state.withLockUnchecked { $0.singlesQueued.insert(provider).inserted }
        guard enqueue else { return }
        queue.async { [self] in
            state.withLockUnchecked { _ = $0.singlesQueued.remove(provider) }
            publish(provider, MacKeychainStore.readAPIKey(for: provider))
        }
    }

    /// Saves (or, for an empty key, removes) `provider`'s key on the Keychain queue, then calls
    /// `completion` on the main actor with whether it was saved and the providers that have a key.
    func save(
        _ key: String,
        for provider: DictationCloudProvider,
        synchronizable: Bool,
        completion: @escaping @MainActor @Sendable (Bool, Set<DictationCloudProvider>) -> Void
    ) {
        queue.async { [self] in
            let saved = MacKeychainStore.saveAPIKey(key, for: provider, synchronizable: synchronizable)
            publish(provider, MacKeychainStore.readAPIKey(for: provider))
            let providers = configuredProviders
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(saved, providers) } }
        }
    }

    /// Stops offering `provider`'s key at once, then removes it on the Keychain queue.
    func delete(_ provider: DictationCloudProvider) {
        let (providers, allRead, onChange) = state.withLockUnchecked { state in
            state.deleting.insert(provider)
            state.keys[provider] = nil
            return (Set(state.keys.keys), state.read.count == DictationCloudProvider.allCases.count, state.onChange)
        }
        notify(onChange, providers, allRead)
        queue.async { [self] in
            MacKeychainStore.deleteAPIKey(for: provider)
            state.withLockUnchecked { _ = $0.deleting.remove(provider) }
            publish(provider, MacKeychainStore.readAPIKey(for: provider))
        }
    }

    /// Re-saves every key with iCloud Keychain sync on or off, on the Keychain queue.
    func updateSynchronizable(_ synchronizable: Bool) {
        queue.async { [self] in
            for provider in DictationCloudProvider.allCases {
                if case .found(let existing) = MacKeychainStore.readAPIKey(for: provider) {
                    _ = MacKeychainStore.saveAPIKey(existing, for: provider, synchronizable: synchronizable)
                }
                publish(provider, MacKeychainStore.readAPIKey(for: provider))
            }
        }
    }

    private func publish(_ provider: DictationCloudProvider, _ result: MacKeychainStore.Read) {
        let (changed, providers, allRead, onChange) = state.withLockUnchecked { state in
            let wasAllRead = state.read.count == DictationCloudProvider.allCases.count
            var key = state.keys[provider]
            switch result {
            case .found(let value):
                key = state.deleting.contains(provider) ? nil : value
                state.read.insert(provider)
            case .missing:
                key = nil
                state.read.insert(provider)
            case .unavailable:
                break
            }
            let allRead = state.read.count == DictationCloudProvider.allCases.count
            let changed = state.keys[provider] != key || allRead != wasAllRead
            state.keys[provider] = key
            return (changed, Set(state.keys.keys), allRead, state.onChange)
        }
        guard changed else { return }
        notify(onChange, providers, allRead)
    }

    private func notify(
        _ onChange: (@MainActor @Sendable (Set<DictationCloudProvider>, Bool) -> Void)?,
        _ providers: Set<DictationCloudProvider>,
        _ allRead: Bool
    ) {
        guard let onChange else { return }
        // In order, after the main queue's earlier work: a newer set never lands before an older one.
        DispatchQueue.main.async { MainActor.assumeIsolated { onChange(providers, allRead) } }
    }
}

/// Keychain storage for BYOK dictation cleanup credentials (Google Gemini, Anthropic Claude,
/// and OpenAI API keys). Every call can wait on a Keychain prompt: the app calls it only through
/// `MacKeychainKeyCache`, never from the main thread or a dictation.
///
/// Keys are NEVER stored in `UserDefaults`, `MacDictationPreferences`, logs, or CloudKit.
/// `synchronizable` defaults to `false` (local Mac Keychain only); users can opt into iCloud
/// Keychain sync (`kSecAttrSynchronizable = true`) from Settings → Dictation.
enum MacKeychainStore {
    private static let service = "com.kmedved.afterword.dictation"

    enum Read: Sendable {
        case found(String)
        /// No item (`errSecItemNotFound`), or an empty one.
        case missing
        /// The read failed: a prompt denied or cancelled, a locked keychain. Says nothing about
        /// whether a key exists.
        case unavailable
    }

    static func readAPIKey(for provider: DictationCloudProvider) -> Read {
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
        switch status {
        case errSecSuccess:
            let data = result as? Data
            let key = data.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let key, !key.isEmpty else { return .missing }
            return .found(key)
        case errSecItemNotFound:
            return .missing
        default:
            return .unavailable
        }
    }

    static func loadAPIKey(for provider: DictationCloudProvider) -> String? {
        if case .found(let key) = readAPIKey(for: provider) { return key }
        return nil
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
