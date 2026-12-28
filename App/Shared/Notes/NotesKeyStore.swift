import Foundation
import Security
import VaultCore

/// The Notes vault's master key (DEC-113): one copy in iCloud Keychain, for the owner's other devices, and one kept
/// on this device in case the first is ever missing. Both are in the Notes access group, which only the iPhone and Mac
/// apps can read. Every query names the group: an item added without one lands in Afterword's main group, which
/// the keyboard reads too.
///
/// Reads and writes generic passwords only; nothing here deletes one.
struct NotesKeyStore: Sendable {
    private static let service = "com.kmedved.afterword.notes"

    let accessGroup: String
    /// Demo runs never put keys in iCloud Keychain.
    let synchronizes: Bool

    init(synchronizes: Bool) {
        accessGroup = Bundle.main.object(forInfoDictionaryKey: "AfterwordNotesKeychainGroup") as? String ?? ""
        self.synchronizes = synchronizes
    }

    /// What the Keychain holds for one vault.
    struct Stored {
        var shared: SecretBytes?
        var local: SecretBytes?
        /// Set when a copy couldn't be read, which isn't the same as it not being there.
        var problem: NotesKeychainError?

        /// The keys to try, iCloud Keychain's first.
        var candidates: [SecretBytes] { [shared, local].compactMap { $0 } }
    }

    func load(vaultID: UUID, recoveryKeyID: Data) -> Stored {
        var stored = Stored()
        do {
            if synchronizes { stored.shared = try read(sharedAccount(vaultID, recoveryKeyID), synced: true) }
        } catch { stored.problem = error }
        do {
            stored.local = try read(localAccount(vaultID, recoveryKeyID), synced: false)
        } catch { stored.problem = error }
        return stored
    }

    /// Saves both copies and reads them back. Only for a key that has just opened this vault or its archive.
    func save(_ key: SecretBytes, vaultID: UUID, recoveryKeyID: Data) throws {
        if synchronizes { try write(key, sharedAccount(vaultID, recoveryKeyID), synced: true) }
        try write(key, localAccount(vaultID, recoveryKeyID), synced: false)
        let stored = load(vaultID: vaultID, recoveryKeyID: recoveryKeyID)
        if let problem = stored.problem { throw problem }
        let copies = stored.candidates
        guard copies.count == (synchronizes ? 2 : 1), copies.allSatisfy({ $0.constantTimeEquals(key) }) else {
            throw NotesKeychainError(status: errSecDecode)
        }
    }

    /// Writes back a copy that's missing, once `key` has opened the vault. A copy that is there but different is left alone.
    func repair(_ stored: Stored, with key: SecretBytes, vaultID: UUID, recoveryKeyID: Data) throws {
        guard stored.problem == nil else { return }
        if synchronizes, stored.shared == nil { try write(key, sharedAccount(vaultID, recoveryKeyID), synced: true) }
        if stored.local == nil { try write(key, localAccount(vaultID, recoveryKeyID), synced: false) }
    }

    /// This device's ID in the vault's history, made on first use.
    func deviceID() throws -> UUID {
        if let saved = try read("device-id", synced: false), let id = UUID(data: saved.withUnsafeBytes { Data($0) }) { return id }
        let id = UUID()
        try write(SecretBytes(copying: id.data), "device-id", synced: false)
        return id
    }

    private func sharedAccount(_ vaultID: UUID, _ recoveryKeyID: Data) -> String {
        "vmk.\(vaultID.uuidString.lowercased()).\(recoveryKeyID.hexString)"
    }

    private func localAccount(_ vaultID: UUID, _ recoveryKeyID: Data) -> String {
        "local-" + sharedAccount(vaultID, recoveryKeyID)
    }

    private func item(_ account: String, synced: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: synced,
            // iOS has only this keychain; on a Mac it's the one with access groups and iCloud.
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    private func read(_ account: String, synced: Bool) throws(NotesKeychainError) -> SecretBytes? {
        var query = item(account, synced: synced)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess: return (result as? Data).map { SecretBytes(copying: $0) }
        case errSecItemNotFound: return nil
        case let status: throw NotesKeychainError(status: status)
        }
    }

    private func write(_ value: SecretBytes, _ account: String, synced: Bool) throws(NotesKeychainError) {
        let query = item(account, synced: synced)
        let attributes: [String: Any] = [
            kSecValueData as String: value.withUnsafeBytes { Data($0) },
            kSecAttrAccessible as String: synced ? kSecAttrAccessibleWhenUnlocked : kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NotesKeychainError(status: status) }
    }
}

struct NotesKeychainError: LocalizedError, Equatable {
    let status: OSStatus

    var errorDescription: String? {
        switch status {
        case errSecInteractionNotAllowed: "The Keychain is locked. Unlock this device and try again."
        case errSecMissingEntitlement: "This copy of Afterword isn’t signed for the Notes keychain group."
        default: "Keychain: \(SecCopyErrorMessageString(status, nil) as String? ?? "error") (\(status))"
        }
    }
}
