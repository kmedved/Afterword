#if os(iOS) || os(macOS)
import AfterwordCore
import Foundation
import Security

/// Where the Private section's key is kept: in iCloud Keychain, which brings it to the owner's other devices, and as a copy
/// that never leaves this one, in case iCloud Keychain is turned off. Both are in an access group that only the iPhone and
/// Mac apps belong to. They are read, and the copy made, only once someone has unlocked the section on this device.
struct PrivateKeychain {
    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? { SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)" }
    }

    private static let service = "com.kmedved.afterword.private"
    private let group = Bundle.main.object(forInfoDictionaryKey: "AfterwordPrivateKeychainGroup") as? String ?? ""

    /// Every key there is. One that is missing from either place is put back there.
    func keys() throws -> [PrivateKey] {
        let synced = try read(isSynced: true), local = try read(isSynced: false)
        for key in local where !synced.contains(key) { try add(key, isSynced: true) }
        for key in synced where !local.contains(key) { try add(key, isSynced: false) }
        return synced + local
    }

    func add(_ key: PrivateKey) throws {
        try add(key, isSynced: true)
        try add(key, isSynced: false)
    }

    private func query(isSynced: Bool) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: true,
            kSecAttrAccessGroup: group,
            kSecAttrService: Self.service,
            kSecAttrSynchronizable: isSynced,
        ]
    }

    private func read(isSynced: Bool) throws -> [PrivateKey] {
        var query = query(isSynced: isSynced)
        query[kSecMatchLimit] = kSecMatchLimitAll
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return (result as? [Data] ?? []).compactMap(PrivateKey.init(keychainData:))
    }

    private func add(_ key: PrivateKey, isSynced: Bool) throws {
        var item = query(isSynced: isSynced)
        item[kSecAttrAccount] = key.name
        item[kSecAttrLabel] = "Afterword Private"
        item[kSecValueData] = key.keychainData
        item[kSecAttrAccessible] = isSynced ? kSecAttrAccessibleWhenUnlocked : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { throw Failure(status: status) }
    }
}
#endif
