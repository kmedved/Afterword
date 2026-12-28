// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import VaultCore

/// Moving DARKO Notes into Afterword's open vault, against the committed v3-era archive.
@Suite struct OpenVaultTests {
    static let archiveURL = FixtureTests.fixturesDirectory("v3").appendingPathComponent("archive.darkoarchive")
    static let archiveSHA256 = "13bc6a4433a21d2cb3eeacf94bd7bffc1da8f40e9fbd2d1822d37fb18bf243d4"

    static func phrase() throws -> RecoveryPhrase { try RecoveryPhrase(parsing: FixtureTests.manifest("v3").recoveryPhrase) }

    static func unlocked() throws -> UnlockedBackup { try BackupReader(url: archiveURL).unlock(phrase()) }

    /// Restores as the app does, keeping the key in a variable instead of the Keychain.
    @discardableResult
    static func restore(_ backup: UnlockedBackup, from url: URL = archiveURL, to destination: URL,
                        nowMs: UInt64 = HybridLogicalClock.currentMilliseconds()) throws -> (receipt: MigrationReceipt, key: SecretBytes) {
        var saved = [SecretBytes]()
        let receipt = try OpenVault.restore(backup, archive: ArchiveFingerprint(contentsOf: url), to: destination, deviceID: UUID(),
                                            nowMs: nowMs, saveKey: { saved.append($0) }, loadKeys: { saved })
        return (receipt, saved[0])
    }

    @Test func fixtureReceiptListsEverything() throws {
        let receipt = try OpenVault.verify(Self.unlocked(), archive: ArchiveFingerprint(contentsOf: Self.archiveURL))
        let inventory = receipt.inventory
        #expect(receipt.archiveSHA256 == Self.archiveSHA256)
        #expect(inventory.vaultID == (try FixtureTests.manifest("v3").vaultID))
        #expect(inventory.failures.isEmpty)
        #expect(inventory.liveItemCount == 7)
        #expect(inventory.count(.note) == 4)
        #expect(inventory.count(.subNote) == 1)
        #expect(inventory.count(.topic) == 2)
        #expect(inventory.deletedItemCount == 1)
        #expect(inventory.revisions.count == 10)
        #expect(inventory.blobs.count == 3)
        #expect(inventory.blobs.allSatisfy { $0.sha256.count == 64 && $0.decryptedByteCount > 0 })
        #expect(try MigrationReceipt.decode(receipt.encoded()) == receipt)
    }

    @Test func restoreKeepsEverythingAndOpensWithoutAPassword() throws {
        let destination = temporaryDirectory()
        let source = try OpenVault.verify(Self.unlocked(), archive: ArchiveFingerprint(contentsOf: Self.archiveURL))
        let (receipt, key) = try Self.restore(Self.unlocked(), to: destination)
        #expect(receipt.inventory == source.inventory)
        #expect(receipt.code == source.code)
        #expect(try OpenVault.receipt(in: destination) == receipt)
        // Nothing is left beside the vault.
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path) == ["vault"])

        let vault = try #require(try OpenVault.open(in: destination, trying: [key], deviceID: UUID()))
        #expect(try vault.migrationInventory() == source.inventory)
        #expect(Set(try vault.allItems().compactMap(\.note?.text)) == Set(try FixtureTests.manifest("v3").archiveNotes))
        #expect(try vault.deletedItems().count == 1)
        #expect(vault.matches(try Self.phrase()))
        vault.close()

        // The same 24 words still open it if the Keychain copies are lost.
        try Vault.open(in: destination, unlocking: .recoveryPhrase(Self.phrase()), deviceID: UUID()).close()
    }

    @Test func aReexportedArchiveRestoresTheSameThings() throws {
        let first = temporaryDirectory()
        let (receipt, key) = try Self.restore(Self.unlocked(), to: first)
        let vault = try #require(try OpenVault.open(in: first, trying: [key], deviceID: UUID()))
        let url = temporaryDirectory("export.darkoarchive")
        try BackupWriter.writeArchive(vault.backupSnapshot(), toFile: url)
        vault.close()

        let again = try Self.restore(BackupReader(url: url).unlock(Self.phrase()), from: url, to: temporaryDirectory()).receipt
        #expect(again.archiveSHA256 != receipt.archiveSHA256)
        #expect(again.inventory == receipt.inventory)
    }

    /// The Mac unlocks with the 24 words; the iPhone uses the master key that arrives through iCloud Keychain.
    @Test func archiveUnlocksWithTheVerifiedMasterKey() throws {
        let masterKey = try Self.unlocked().masterKey
        let receipt = try Self.restore(BackupReader(url: Self.archiveURL).unlock(masterKey: masterKey), to: temporaryDirectory()).receipt
        #expect(receipt.inventory.liveItemCount == 7)
        #expect(throws: VaultError.authenticationFailed) {
            _ = try BackupReader(url: Self.archiveURL).unlock(masterKey: SecretBytes(randomCount: 32))
        }
    }

    @Test func existingNotesAreNeverReplaced() throws {
        let destination = temporaryDirectory()
        let vault = try OpenVault.create(in: destination, recoveryPhrase: .generate(), deviceID: UUID())
        #expect(try vault.isUnused())
        try vault.create(note("Mine"), commit: true)
        #expect(try !vault.isUnused())
        let key = vault.masterKeyCopy()
        vault.close()
        #expect(throws: VaultError.self) { try Self.restore(Self.unlocked(), to: destination) }
        let reopened = try #require(try OpenVault.open(in: destination, trying: [SecretBytes(randomCount: 32), key], deviceID: UUID()))
        #expect(try reopened.allItems().compactMap(\.note?.text) == ["Mine"])
        reopened.close()
        #expect(try OpenVault.open(in: destination, trying: [SecretBytes(randomCount: 32)], deviceID: UUID()) == nil)
    }

    @Test func aRestoreThatCantBeReopenedLeavesNothing() throws {
        let destination = temporaryDirectory()
        // The Keychain gave back some other key.
        #expect(throws: VaultError.authenticationFailed) {
            try OpenVault.restore(Self.unlocked(), archive: ArchiveFingerprint(contentsOf: Self.archiveURL), to: destination,
                                  deviceID: UUID(), saveKey: { _ in }, loadKeys: { [SecretBytes(randomCount: 32)] })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path).isEmpty)
    }

    @Test func damageIsRefusedBeforeAnythingIsWritten() throws {
        var data = try Data(contentsOf: Self.archiveURL)
        data[data.count - 40] ^= 1
        let damaged = temporaryDirectory("damaged.darkoarchive")
        try data.write(to: damaged)
        let destination = temporaryDirectory()
        #expect(throws: VaultError.self) {
            try Self.restore(BackupReader(url: damaged).unlock(Self.phrase()), from: damaged, to: destination)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    /// Pruning, expiry, a changed attachment and an extra note all show up.
    @Test func inventoryNoticesEveryKindOfLoss() throws {
        let source = try OpenVault.verify(Self.unlocked(), archive: ArchiveFingerprint(contentsOf: Self.archiveURL)).inventory
        func differences(after change: (Vault) throws -> Void) throws -> [String] {
            let directory = temporaryDirectory()
            let key = try Self.restore(Self.unlocked(), to: directory).key
            let vault = try #require(try OpenVault.open(in: directory, trying: [key], deviceID: UUID()))
            defer { vault.close() }
            try change(vault)
            return source.differences(from: try vault.migrationInventory())
        }
        #expect(try differences { _ in }.isEmpty)
        #expect(try differences { try $0.pruneRevisions(policy: RetentionPolicy(fullHistoryDays: 0, maximumRevisions: 1)) }
            .contains { $0.hasSuffix("versions missing") })
        #expect(try !differences { try $0.eraseDeleted(before: .max >> 17) }.isEmpty)
        #expect(try !differences { try $0.create(note("Extra"), commit: true) }.isEmpty)
        #expect(try !differences { try $0.create(note("Draft"), commit: false) }.isEmpty)
        #expect(try !differences { vault in
            let blob = try vault.blobRecords()[0]
            try FileManager.default.removeItem(at: BlobFiles.url(blob.id, in: vault.directory))
        }.isEmpty)
        #expect(try !differences { vault in
            let url = BlobFiles.url(try vault.blobRecords()[0].id, in: vault.directory)
            var bytes = try Data(contentsOf: url)
            bytes[bytes.count - 1] ^= 1
            try bytes.write(to: url)
        }.isEmpty)
    }

    @Test func cleanupWaitsUntilARestoredVaultHasSettled() throws {
        let destination = temporaryDirectory()
        let restored: UInt64 = 1_800_000_000_000
        try Self.restore(Self.unlocked(), to: destination, nowMs: restored)
        let day: UInt64 = 86_400_000
        #expect(!OpenVault.allowsCleanup(in: destination, nowMs: restored))
        #expect(!OpenVault.allowsCleanup(in: destination, nowMs: restored + 14 * day - 1))
        #expect(OpenVault.allowsCleanup(in: destination, nowMs: restored + 14 * day))
        try Data("damaged".utf8).write(to: destination.appendingPathComponent(OpenVault.receiptFileName))
        #expect(!OpenVault.allowsCleanup(in: destination, nowMs: .max))

        let created = temporaryDirectory()
        try OpenVault.create(in: created, recoveryPhrase: .generate(), deviceID: UUID()).close()
        #expect(OpenVault.allowsCleanup(in: created))
    }
}
