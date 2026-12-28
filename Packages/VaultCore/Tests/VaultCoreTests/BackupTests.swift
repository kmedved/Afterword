// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import VaultCore

@Suite struct BackupTests {
    @Test func backupAndReadBack() throws {
        let t = try TestVault.make()
        let a = try t.vault.create(note("Alpha"), commit: true)
        _ = try t.vault.create(note("Beta"), commit: true)
        _ = try t.vault.create(note("draft only"), commit: false)
        let root = temporaryDirectory("backup")

        let result = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        #expect(result.generation == 1)
        #expect(result.itemCount == 2)

        let backup = try BackupReader(directory: root).unlock(t.recovery)
        let contents = try backup.contents()
        let texts = Set(try contents.currentItems().compactMap(\.note?.text))
        #expect(texts == ["Alpha", "Beta"])
        #expect(try contents.currentItems().contains { $0.id == a.id })

        let verification = backup.verify()
        #expect(verification.allHealthy)
        #expect(verification.latest?.itemCount == 2)
    }

    @Test func incrementalBackupsReuseObjectsAndKeepGenerations() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("one"), commit: true)
        let root = temporaryDirectory("backup")
        let first = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root, retainGenerations: 2)
        #expect(first.objectsWritten == 1)

        try t.vault.saveDraft(item.id, note("two"))
        try t.vault.commitDraft(item.id)
        let second = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root, retainGenerations: 2)
        #expect(second.objectsWritten == 1 && second.objectsReused == 1)

        try t.vault.delete(item.id)
        let third = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root, retainGenerations: 2)
        #expect(third.generation == 3)
        #expect(third.manifestsRemoved == 1)

        let backup = try BackupReader(directory: root).unlock(t.recovery)
        #expect(try backup.generations() == [2, 3])
        // Generation 2 still holds the note even though it was deleted in 3.
        #expect(try backup.contents(generation: 2).currentItems().first?.note?.text == "two")
        #expect(try backup.contents().currentItems().isEmpty)
        #expect(backup.verify().allHealthy)
    }

    @Test func garbageCollectionDropsUnreferencedObjects() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("v0"), commit: true)
        let root = temporaryDirectory("backup")
        for index in 1 ... 4 {
            try t.vault.saveDraft(item.id, note("v\(index)"))
            try t.vault.commitDraft(item.id)
            try t.vault.pruneRevisions(policy: RetentionPolicy(fullHistoryDays: 0, maximumRevisions: 1),
                                       nowMs: HybridLogicalClock.currentMilliseconds() + 1)
            // Pretend the run happens two days later so earlier objects are
            // past the orphan grace period.
            _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root, retainGenerations: 1,
                                       nowMs: HybridLogicalClock.currentMilliseconds() + 2 * 86_400_000)
        }
        let store = DirectoryBackupStore(root: root)
        #expect(try store.generations().count == 1)
        #expect(try store.objectIDs().count == 1)
    }

    @Test func verifyReportsMissingAndCorruptedFiles() throws {
        let t = try TestVault.make()
        _ = try t.vault.create(note("a"), commit: true)
        _ = try t.vault.create(note("b"), commit: true)
        let root = temporaryDirectory("backup")
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        let store = DirectoryBackupStore(root: root)
        let objects = Array(try store.objectIDs())
        try FileManager.default.removeItem(at: store.objectURL(objects[0]))
        var corrupted = try Data(contentsOf: store.objectURL(objects[1]))
        corrupted[corrupted.count / 2] ^= 0xff
        try corrupted.write(to: store.objectURL(objects[1]))

        let verification = try BackupReader(directory: root).unlock(t.recovery).verify()
        #expect(!verification.latestIsHealthy)
        #expect(verification.latest?.problems.count == 2)
    }

    @Test func wrongRecoveryKeyAndForeignVaultAreRejected() throws {
        let t = try TestVault.make()
        _ = try t.vault.create(note("a"), commit: true)
        let root = temporaryDirectory("backup")
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        #expect(throws: VaultError.recoveryKeyMismatch) { try BackupReader(directory: root).unlock(.generate()) }

        let other = try TestVault.make()
        #expect(throws: VaultError.vaultMismatch) {
            try BackupWriter.write(try other.vault.backupSnapshot(), toDirectory: root)
        }
    }

    @Test func tamperedManifestIsRejected() throws {
        let t = try TestVault.make()
        _ = try t.vault.create(note("a"), commit: true)
        let root = temporaryDirectory("backup")
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        let store = DirectoryBackupStore(root: root)
        var manifest = try store.readManifest(1)
        manifest[40] ^= 1
        try store.writeManifest(1, manifest)
        let backup = try BackupReader(directory: root).unlock(t.recovery)
        #expect(throws: VaultError.self) { try backup.contents() }
        #expect(!backup.verify().latestIsHealthy)

        // Renaming generation 1 to 2 is also caught (generation is bound).
        let fresh = temporaryDirectory("backup")
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: fresh)
        let freshStore = DirectoryBackupStore(root: fresh)
        try FileManager.default.moveItem(at: freshStore.manifestURL(1), to: freshStore.manifestURL(2))
        #expect(throws: VaultError.self) { try BackupReader(directory: fresh).unlock(t.recovery).contents() }
    }

    @Test func rotatedKeysRevokeTheOldRecoveryKey() throws {
        let t = try TestVault.make()
        _ = try t.vault.create(note("a"), commit: true)
        let root = temporaryDirectory("backup")
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        // An attacker kept a copy of the old header (and has the old words).
        let oldHeader = try Data(contentsOf: DirectoryBackupStore(root: root).headerURL)

        let newPhrase = try t.vault.rotateKeys(currentPassphraseKey: try currentKey(t))
        _ = try t.vault.create(note("written after rotation"), commit: true)
        let second = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        #expect(second.objectsReused == 0)

        let backup = try BackupReader(directory: root).unlock(newPhrase)
        #expect(Set(try backup.contents().currentItems().compactMap(\.note?.text)) == ["a", "written after rotation"])
        #expect(throws: VaultError.recoveryKeyMismatch) { try BackupReader(directory: root).unlock(t.recovery) }

        // Restoring the old header doesn't let the old key read the new generation.
        try oldHeader.write(to: DirectoryBackupStore(root: root).headerURL)
        let old = try BackupReader(directory: root).unlock(t.recovery)
        #expect(throws: VaultError.self) { try old.contents(generation: second.generation) }
    }

    @Test func rotationNeedsTheCurrentPassphraseAndKeepsNotesReadable() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("keep me"), commit: true)
        let header = t.vault.header
        let wrong = try PassphraseKey.derive(passphrase: "wrong", deviceSecret: t.deviceSecret, kdf: header.kdf, vaultID: header.vaultID)
        #expect(throws: VaultError.authenticationFailed) { try t.vault.rotateKeys(currentPassphraseKey: wrong) }

        let oldMasterKey = t.vault.masterKeyCopy()
        let newPhrase = try t.vault.rotateKeys(currentPassphraseKey: try currentKey(t))
        #expect(!t.vault.masterKeyCopy().constantTimeEquals(oldMasterKey))
        #expect(try t.vault.item(item.id).note?.text == "keep me")
        t.vault.close()
        // Passphrase, new Recovery Key and new master key all open it; the old ones don't.
        try Vault.open(in: t.directory, passphrase: t.passphrase, deviceSecret: t.deviceSecret, deviceID: t.deviceID).close()
        try Vault.open(in: t.directory, unlocking: .recoveryPhrase(newPhrase), deviceID: t.deviceID).close()
        #expect(throws: VaultError.recoveryKeyMismatch) {
            try Vault.open(in: t.directory, unlocking: .recoveryPhrase(t.recovery), deviceID: t.deviceID)
        }
        #expect(throws: VaultError.authenticationFailed) {
            try Vault.open(in: t.directory, unlocking: .masterKey(oldMasterKey), deviceID: t.deviceID)
        }
    }

    private func currentKey(_ t: TestVault) throws -> PassphraseKey {
        try PassphraseKey.derive(passphrase: t.passphrase, deviceSecret: t.deviceSecret, kdf: t.vault.header.kdf, vaultID: t.vault.vaultID)
    }

    @Test func damagedObjectIsRewrittenNotReused() throws {
        let t = try TestVault.make()
        _ = try t.vault.create(note("a"), commit: true)
        let root = temporaryDirectory("backup")
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        let store = DirectoryBackupStore(root: root)
        let object = try #require(try store.objectIDs().first)
        var data = try store.readObject(object)
        data[10] ^= 1
        try store.writeObject(object, data)
        let second = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        #expect(second.objectsWritten == 1 && second.objectsReused == 0)
        let verification = try BackupReader(directory: root).unlock(t.recovery).verify()
        #expect(verification.latestIsHealthy)
        #expect(!verification.allHealthy)
    }

    @Test func concurrentWritersDontOverwriteEachOther() throws {
        // Simulates another device that claimed the next generation number.
        let t = try TestVault.make()
        _ = try t.vault.create(note("a"), commit: true)
        let root = temporaryDirectory("backup")
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        let store = DirectoryBackupStore(root: root)
        #expect(try store.writeManifestIfAbsent(2, try store.readManifest(1)) == true)
        #expect(try store.writeManifestIfAbsent(2, Data("x".utf8)) == false)
        let result = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        #expect(result.generation == 3)
    }

    @Test func absurdKDFParametersAreRefused() throws {
        let params = KDFParams(unchecked: 1_000_000, memLimitBytes: 64 << 30, salt: Data(count: 16))
        #expect(throws: VaultError.self) {
            try KeyDerivation.passphraseKEK(passphrase: "x", deviceSecret: SecretBytes(randomCount: 32), params: params, vaultID: UUID())
        }
    }

    @Test func archiveRoundTripAndRestore() throws {
        let t = try TestVault.make()
        let folder = try t.vault.create(topic("Work"), commit: true)
        let item = try t.vault.create(note("Meeting notes", topic: folder.id), commit: true)
        try t.vault.saveDraft(item.id, note("Meeting notes v2", topic: folder.id))
        try t.vault.commitDraft(item.id)
        let archive = try BackupWriter.archive(try t.vault.backupSnapshot())

        let reader = try BackupReader(archive: archive)
        #expect(reader.header.vaultID == t.vault.vaultID)
        let unlocked = try reader.unlock(t.recovery)
        #expect(unlocked.verify().allHealthy)
        let contents = try unlocked.contents()

        // Restore onto a "new phone": new passphrase, new device secret.
        let newDirectory = temporaryDirectory("restored")
        let newSecret = SecretBytes(randomCount: 32)
        let key = try PassphraseKey.derive(passphrase: "new phone", deviceSecret: newSecret, kdf: fastKDF(), vaultID: contents.header.vaultID)
        let restored = try Vault.restore(from: contents, in: newDirectory, passphraseKey: key, deviceID: UUID())
        #expect(try restored.item(item.id).note?.text == "Meeting notes v2")
        #expect(try restored.revisions(of: item.id).count == 2)
        #expect(restored.matches(t.recovery))
        restored.close()

        let reopened = try Vault.open(in: newDirectory, passphrase: "new phone", deviceSecret: newSecret, deviceID: UUID())
        #expect(try reopened.allItems().count == 2)
        // New edits on the restored vault continue the same history.
        try reopened.saveDraft(item.id, note("after restore", topic: folder.id))
        try reopened.commitDraft(item.id)
        #expect(try reopened.revisions(of: item.id).first?.parentRevisionID == contents.items.first { $0.itemID == item.id }?.headRevisionID)
        reopened.close()
    }

    @Test func archiveRejectsGarbage() {
        #expect(throws: VaultError.self) { try BackupReader(archive: Data("not an archive".utf8)) }
        var truncated = Data("DARKOARC".utf8)
        truncated.append(1)
        #expect(throws: VaultError.self) { try BackupReader(archive: truncated) }
    }

    @Test func coordinatedWriteWorks() throws {
        let t = try TestVault.make()
        _ = try t.vault.create(note("a"), commit: true)
        let root = temporaryDirectory("backup")
        let result = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root, coordinated: true)
        #expect(result.generation == 1)
        #expect(try BackupReader(directory: root).unlock(t.recovery).verify().allHealthy)
    }

    @Test func evictedPlaceholdersAreListedUnderTheirRealNames() {
        #expect(DirectoryBackupStore.realName(".00000000000000000003.manifest.icloud") == "00000000000000000003.manifest")
        #expect(DirectoryBackupStore.realName("abc.object") == "abc.object")
    }

    @Test func evictedManifestCountsAsTakenAndIsRemovedWithItsGeneration() throws {
        let t = try TestVault.make()
        _ = try t.vault.create(note("a"), commit: true)
        let root = temporaryDirectory("backup")
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        let store = DirectoryBackupStore(root: root)
        // Another device's generation 2, not downloaded yet.
        let placeholder = DirectoryBackupStore.placeholderURL(for: store.manifestURL(2))
        try Data().write(to: placeholder)
        #expect(try store.generations() == [1, 2])
        #expect(try store.writeManifestIfAbsent(2, Data("x".utf8)) == false)
        try store.deleteManifest(2)
        #expect(!FileManager.default.fileExists(atPath: placeholder.path))
        #expect(try store.generations() == [1])
    }
}
