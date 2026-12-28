// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// A vault without a password (Afterword Notes, DEC-113). Its master key lives in the Keychain, so notes open
/// with the app; the 24-word Recovery Key opens it if every Keychain copy is lost.
///
/// The vault format is unchanged: the password slot is filled under a random key that is thrown away.
public enum OpenVault {
    public static let receiptFileName = "migration-receipt.json"
    /// How long a restored vault keeps everything it came with, while the archive and the old app are still
    /// there to compare with. Retention, expiry and attachment cleanup start after that.
    public static let settlingDays: UInt64 = 14

    // MARK: Creating and opening

    /// Creates an empty vault.
    public static func create(in directory: URL, recoveryPhrase: RecoveryPhrase, deviceID: UUID) throws(VaultError) -> Vault {
        try Vault.create(in: directory, passphraseKey: unusedPassphraseKey(vaultID: UUID()), recoveryPhrase: recoveryPhrase, deviceID: deviceID)
    }

    /// Opens the vault with the first key that fits. Nil when none does: a key that doesn't unwrap this vault's
    /// space keys changes nothing. Any other problem is thrown.
    public static func open(in directory: URL, trying keys: [SecretBytes], deviceID: UUID) throws(VaultError) -> Vault? {
        for key in keys {
            do throws(VaultError) {
                return try Vault.open(in: directory, unlocking: .masterKey(key), deviceID: deviceID)
            } catch .authenticationFailed {
                continue
            }
        }
        return nil
    }

    /// Nobody can derive this key again, which is the point: there is no password to guess.
    private static func unusedPassphraseKey(vaultID: UUID) throws(VaultError) -> PassphraseKey {
        PassphraseKey(
            vaultID: vaultID,
            kdf: try KDFParams(opsLimit: KDFParams.minimumOpsLimit, memLimitBytes: KDFParams.minimumMemLimitBytes),
            kek: SecretBytes(randomCount: 32)
        )
    }

    // MARK: Moving in from DARKO Notes

    /// Checks an unlocked archive completely: the hashes, every live and deleted item, every saved version and every
    /// attachment. Changes nothing. Slow for large archives: call it off the main actor.
    public static func verify(_ backup: UnlockedBackup, archive: ArchiveFingerprint,
                              nowMs: UInt64 = HybridLogicalClock.currentMilliseconds()) throws(VaultError) -> MigrationReceipt {
        try inspect(backup, archive: archive, nowMs: nowMs).receipt
    }

    /// Restores an unlocked archive to `destination`, keeping its vault ID, master key, Recovery Key and full history.
    ///
    /// Everything happens in a new folder beside `destination`: the restored vault is closed, reopened with the key
    /// read back through `loadKeys`, and compared with the archive. Only a vault that matches completely is moved
    /// into place, together with its receipt. An existing vault is never touched, and if anything fails only the
    /// new folder is removed. Slow: call it off the main actor.
    public static func restore(
        _ backup: UnlockedBackup,
        archive: ArchiveFingerprint,
        to destination: URL,
        deviceID: UUID,
        nowMs: UInt64 = HybridLogicalClock.currentMilliseconds(),
        saveKey: (SecretBytes) throws -> Void,
        loadKeys: () throws -> [SecretBytes]
    ) throws -> MigrationReceipt {
        // Only succeeds on an empty folder.
        rmdir(destination.path)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw VaultError.invalidArgument("there are already notes here; nothing was replaced")
        }
        let (contents, receipt) = try inspect(backup, archive: archive, nowMs: nowMs)

        let staging = destination.deletingLastPathComponent().appendingPathComponent("Restoring-\(UUID().uuidString)", isDirectory: true)
        do {
            #if os(iOS)
            let attributes: [FileAttributeKey: Any]? = [.protectionKey: FileProtectionType.complete]
            #else
            let attributes: [FileAttributeKey: Any]? = nil
            #endif
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: attributes)
            try Vault.restore(from: contents, in: staging, passphraseKey: unusedPassphraseKey(vaultID: contents.header.vaultID),
                              deviceID: deviceID).close()

            try saveKey(contents.masterKey)
            guard let vault = try open(in: staging, trying: try loadKeys(), deviceID: deviceID) else { throw VaultError.authenticationFailed }
            defer { vault.close() }
            let differences = receipt.inventory.differences(from: try vault.migrationInventory())
            guard differences.isEmpty else {
                throw VaultError.corrupted("the restored notes don't match the archive: \(differences.prefix(5).joined(separator: "; "))")
            }
            vault.close()

            try receipt.encoded().write(to: staging.appendingPathComponent(receiptFileName), options: .atomic)
            try FileManager.default.moveItem(at: staging, to: destination)
            return receipt
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    /// The receipt of the archive this vault came from, or nil for a vault that was created here.
    public static func receipt(in directory: URL) throws -> MigrationReceipt? {
        let url = directory.appendingPathComponent(receiptFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try MigrationReceipt.decode(Data(contentsOf: url))
    }

    /// Whether old versions may be thinned out, expired deletions erased and unused attachment files removed.
    /// Not while a restored vault is settling in, and not when its receipt can't be read.
    public static func allowsCleanup(in directory: URL, nowMs: UInt64 = HybridLogicalClock.currentMilliseconds()) -> Bool {
        do {
            guard let receipt = try receipt(in: directory) else { return true }
            return nowMs >= receipt.verifiedMs + settlingDays * 86_400_000
        } catch {
            return false
        }
    }

    private static func inspect(_ backup: UnlockedBackup, archive: ArchiveFingerprint, nowMs: UInt64)
        throws(VaultError) -> (contents: BackupContents, receipt: MigrationReceipt) {
        guard let latest = backup.verify().latest else { throw .notFound("no notes in this archive") }
        guard latest.isHealthy else { throw .corrupted(latest.problems.prefix(5).joined(separator: "; ")) }
        let contents = try backup.contents(generation: latest.generation)
        let inventory = contents.migrationInventory()
        guard inventory.failures.isEmpty else { throw .corrupted(inventory.failures.prefix(5).joined(separator: "; ")) }
        return (contents, MigrationReceipt(archive: archive, createdMs: contents.createdMs, inventory: inventory, nowMs: nowMs))
    }
}
