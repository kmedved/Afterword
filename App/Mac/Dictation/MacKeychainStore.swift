#if os(macOS)
import AfterwordCore
import Foundation
import os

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
        /// Providers whose read is waiting on the queue (not yet started). Refreshes asked for
        /// meanwhile join it, so a prompt nobody answers never holds up a growing pile of reads.
        var queued: Set<DictationCloudProvider> = []
        /// Cleared in Settings, the Keychain delete still queued (maybe behind a prompt): never
        /// offered meanwhile, whatever an earlier read finds.
        var deleting: Set<DictationCloudProvider> = []
        var lastSyncedRefresh: TimeInterval = 0
        var onChange: (@MainActor @Sendable (Set<DictationCloudProvider>) -> Void)?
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
    /// (after a provider's read, save, delete or sync change).
    func setOnChange(_ handler: (@MainActor @Sendable (Set<DictationCloudProvider>) -> Void)?) {
        state.withLockUnchecked { $0.onChange = handler }
    }

    /// Re-reads every provider's key on the Keychain queue. Each is published as soon as its own read
    /// finishes, so one stuck on a prompt doesn't hold back the ones before it.
    func refresh() {
        DictationCloudProvider.allCases.forEach(refresh)
    }

    /// Re-reads one provider's key on the Keychain queue: after a cloud cleanup uses it, so a key
    /// removed outside Afterword stops being used, without re-reading (and re-prompting for) the
    /// other providers on every dictation.
    func refresh(_ provider: DictationCloudProvider) {
        guard state.withLockUnchecked({ $0.queued.insert(provider).inserted }) else { return }
        queue.async { [self] in
            state.withLockUnchecked { _ = $0.queued.remove(provider) }
            publish(provider, ProviderKeyStore.readAPIKey(for: provider))
        }
    }

    /// Checks only the Data Protection Keychain (never the legacy login keychain, so zero prompts)
    /// for providers not yet cached, picking up iCloud Keychain keys synced after launch.
    func refreshSynced(minInterval: TimeInterval = 60) {
        let now = ProcessInfo.processInfo.systemUptime
        let missing: [DictationCloudProvider] = state.withLockUnchecked { state in
            if minInterval > 0, now - state.lastSyncedRefresh < minInterval { return [] }
            let toCheck = DictationCloudProvider.allCases.filter {
                state.keys[$0] == nil && !state.deleting.contains($0) && state.queued.insert($0).inserted
            }
            if !toCheck.isEmpty { state.lastSyncedRefresh = now }
            return toCheck
        }
        for provider in missing {
            queue.async { [self] in
                state.withLockUnchecked { _ = $0.queued.remove(provider) }
                if case .found(let key) = ProviderKeyStore.readSyncedAPIKey(for: provider) {
                    publish(provider, .found(key))
                }
            }
        }
    }

    /// Saves (or, for an empty key, removes) `provider`'s key on the Keychain queue.
    func save(_ key: String, for provider: DictationCloudProvider, synchronizable: Bool) {
        queue.async { [self] in
            ProviderKeyStore.saveAPIKey(key, for: provider, synchronizable: synchronizable)
            publish(provider, ProviderKeyStore.readAPIKey(for: provider))
        }
    }

    /// Stops offering `provider`'s key at once, then removes it on the Keychain queue.
    func delete(_ provider: DictationCloudProvider) {
        state.withLockUnchecked { _ = $0.deleting.insert(provider) }
        publish(provider, .missing)
        queue.async { [self] in
            ProviderKeyStore.deleteAPIKey(for: provider)
            state.withLockUnchecked { _ = $0.deleting.remove(provider) }
            publish(provider, ProviderKeyStore.readAPIKey(for: provider))
        }
    }

    /// Re-saves every key with iCloud Keychain sync on or off, on the Keychain queue.
    func updateSynchronizable(_ synchronizable: Bool) {
        queue.async { [self] in
            for provider in DictationCloudProvider.allCases {
                if let existing = ProviderKeyStore.loadAPIKey(for: provider) {
                    ProviderKeyStore.saveAPIKey(existing, for: provider, synchronizable: synchronizable)
                }
                publish(provider, ProviderKeyStore.readAPIKey(for: provider))
            }
        }
    }

    private func publish(_ provider: DictationCloudProvider, _ result: ProviderKeyStore.Read) {
        let (providers, onChange) = state.withLockUnchecked { state in
            let before = state.keys[provider]
            switch result {
            case .found(let key): state.keys[provider] = state.deleting.contains(provider) ? nil : key
            case .missing: state.keys[provider] = nil
            case .unavailable: break // A denied prompt or a locked keychain says nothing about the key.
            }
            return (Set(state.keys.keys), state.keys[provider] == before ? nil : state.onChange)
        }
        guard let onChange else { return }
        // In order, after the main queue's earlier work: a newer set never lands before an older one.
        DispatchQueue.main.async { MainActor.assumeIsolated { onChange(providers) } }
    }
}
#endif
