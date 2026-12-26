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
/// so cloud cleanup is skipped and dictation lands with the local fallback. iCloud Keychain's keys never
/// prompt and don't wait for it.
final class MacKeychainKeyCache: Sendable {
    static let shared = MacKeychainKeyCache()

    private struct State {
        var slots: [DictationCloudProvider: ProviderKeyStore.Slots] = [:]
        /// Every provider with a key, and its keys in order.
        var keys: [DictationCloudProvider: [CloudAPIKey]] = [:]
        /// Providers whose read is waiting on the queue (not yet started). Refreshes asked for
        /// meanwhile join it, so a prompt nobody answers never holds up a growing pile of reads.
        var queued: Set<DictationCloudProvider> = []
        var isSyncedReadQueued = false
        /// Removed or replaced in Settings, the Keychain write still queued (maybe behind a prompt):
        /// never offered meanwhile, whatever an earlier read finds.
        var dropped: Set<CloudAPIKey.ID> = []
        var onChange: (@MainActor @Sendable ([DictationCloudProvider: [CloudAPIKey]]) -> Void)?
    }

    private let queue = DispatchQueue(label: "com.kmedved.afterword.keychain", qos: .userInitiated)
    /// iCloud Keychain's keys are read here, never behind a prompt that holds up `queue`.
    private let syncedQueue = DispatchQueue(label: "com.kmedved.afterword.keychain.synced", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// The provider's keys from the last reads that finished, in order. Never touches the Keychain.
    func keys(for provider: DictationCloudProvider) -> [CloudAPIKey] {
        state.withLockUnchecked { $0.keys[provider] ?? [] }
    }

    /// Every provider with a key, as of the last reads that finished. Never touches the Keychain.
    var allKeys: [DictationCloudProvider: [CloudAPIKey]] {
        state.withLockUnchecked { $0.keys }
    }

    /// Called on the main actor with every provider's keys whenever they changed (after a read or
    /// an edit).
    func setOnChange(_ handler: (@MainActor @Sendable ([DictationCloudProvider: [CloudAPIKey]]) -> Void)?) {
        state.withLockUnchecked { $0.onChange = handler }
    }

    /// Re-reads every provider's keys on the Keychain queue. Each is published as soon as its own read
    /// finishes, so one stuck on a prompt doesn't hold back the ones before it.
    func refresh() {
        DictationCloudProvider.allCases.forEach(refresh)
    }

    /// Re-reads one provider's keys on the Keychain queue: after a cloud cleanup uses them, so a key
    /// removed outside Afterword stops being used, without re-reading (and re-prompting for) the
    /// other providers on every dictation.
    func refresh(_ provider: DictationCloudProvider) {
        guard state.withLockUnchecked({ $0.queued.insert(provider).inserted }) else { return }
        queue.async { [self] in
            state.withLockUnchecked { _ = $0.queued.remove(provider) }
            readSynced()
            let local = ProviderKeyStore.readLocal(provider, known: slots(for: provider))
            publish { $0.slots[provider, default: .init()].local = local }
        }
    }

    /// Re-reads only iCloud Keychain's keys (one query, about 2 ms, and never a prompt), so a key
    /// added, replaced or removed on another device is used from the next dictation on.
    func refreshSynced() {
        guard state.withLockUnchecked({ state in
            defer { state.isSyncedReadQueued = true }
            return !state.isSyncedReadQueued
        }) else { return }
        syncedQueue.async { [self] in
            state.withLockUnchecked { $0.isSyncedReadQueued = false }
            readSynced()
        }
    }

    /// Adds, replaces or removes a key on the Keychain queue. One taken away stops being offered at once.
    func edit(_ edit: ProviderKeyEdit, for provider: DictationCloudProvider, synchronizable: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            if let dropped = edit.dropped { publish { $0.dropped.insert(dropped.id) } }
            queue.async { [self] in
                let saved = ProviderKeyStore.save(edit, for: provider, synchronizable: synchronizable)
                publish {
                    if let saved { $0.slots[provider] = saved }
                    if let dropped = edit.dropped { $0.dropped.remove(dropped.id) }
                }
                // After any read of syncedQueue's that began before this write.
                refreshSynced()
                continuation.resume(returning: saved != nil)
            }
        }
    }

    /// Re-saves every key with iCloud Keychain sync on or off, on the Keychain queue.
    func updateSynchronizable(_ synchronizable: Bool) {
        queue.async { [self] in
            for provider in DictationCloudProvider.allCases {
                if let saved = ProviderKeyStore.updateSynchronizable(synchronizable, for: provider) {
                    publish { $0.slots[provider] = saved }
                }
            }
            refreshSynced()
        }
    }

    private func slots(for provider: DictationCloudProvider) -> ProviderKeyStore.Slots {
        state.withLockUnchecked { $0.slots[provider] ?? .init() }
    }

    private func readSynced() {
        guard let all = ProviderKeyStore.readAll() else { return }
        publish { state in
            for provider in DictationCloudProvider.allCases {
                state.slots[provider, default: .init()].synced = all[provider]?.synced ?? [:]
                state.slots[provider, default: .init()].protectedLocal = all[provider]?.protectedLocal ?? [:]
            }
        }
    }

    private func publish(_ change: (inout State) -> Void) {
        let (keys, onChange) = state.withLockUnchecked { state in
            let before = state.keys
            change(&state)
            state.keys = state.slots.reduce(into: [:]) { keys, entry in
                let usable = entry.value.keys(for: entry.key).filter { !state.dropped.contains($0.id) }
                if !usable.isEmpty { keys[entry.key] = usable }
            }
            return (state.keys, state.keys == before ? nil : state.onChange)
        }
        guard let onChange else { return }
        // In order, after the main queue's earlier work: a newer set never lands before an older one.
        DispatchQueue.main.async { MainActor.assumeIsolated { onChange(keys) } }
    }
}
#endif
