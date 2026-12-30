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

    /// Every key there is. One that is missing from either place is put back there. Either place alone will do, but only both
    /// can say that there is no key. Without `mayUseICloud`, when the Apple Account that is signed in isn't known to be the
    /// library's, only what this device kept: the other keys may be someone else's.
    func keys(mayUseICloud: Bool) throws -> [PrivateKey] {
        guard mayUseICloud else { return try read(isSynced: false) }
        let synced = Result { try read(isSynced: true) }, local = Result { try read(isSynced: false) }
        guard let inICloud = try? synced.get(), let here = try? local.get() else {
            let keys = ((try? synced.get()) ?? []) + ((try? local.get()) ?? [])
            if keys.isEmpty { return try synced.get() + local.get() }
            return keys
        }
        for key in here where !inICloud.contains(key) { try? add(key, isSynced: true) }
        for key in inICloud where !here.contains(key) { try? add(key, isSynced: false) }
        return inICloud + here
    }

    /// A new key. It isn't used before it is kept.
    func add(_ key: PrivateKey, mayUseICloud: Bool) throws {
        try add(key, isSynced: false)
        if mayUseICloud { try add(key, isSynced: true) }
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

    /// A search for several passwords may not return what is in them, so that is read one by one.
    private func read(isSynced: Bool) throws -> [PrivateKey] {
        let query = query(isSynced: isSynced)
        let items = try copy(query.merging([kSecMatchLimit: kSecMatchLimitAll, kSecReturnAttributes: true]) { $1 }) as? [[CFString: Any]] ?? []
        return try items.compactMap { item in
            guard let account = item[kSecAttrAccount] as? String else { return nil }
            return try (copy(query.merging([kSecAttrAccount: account, kSecReturnData: true]) { $1 }) as? Data).flatMap(PrivateKey.init(keychainData:))
        }
    }

    /// Nil when there is nothing.
    private func copy(_ query: [CFString: Any]) throws -> CFTypeRef? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
        return result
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
