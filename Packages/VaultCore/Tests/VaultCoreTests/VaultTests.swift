// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import VaultCore

@Suite struct VaultUnlockTests {
    @Test func createAndReopenWithPassphrase() throws {
        let t = try TestVault.make()
        let created = try t.vault.create(note("Hello\nworld"), commit: true)
        let reopened = try t.reopen()
        defer { reopened.close() }
        #expect(try reopened.item(created.id).note?.text == "Hello\nworld")
        #expect(reopened.vaultID == t.vault.vaultID)
    }

    @Test func wrongPassphraseOrDeviceSecretFails() throws {
        let t = try TestVault.make()
        t.vault.close()
        #expect(throws: VaultError.authenticationFailed) {
            try Vault.open(in: t.directory, passphrase: "correct horse battery stapler", deviceSecret: t.deviceSecret, deviceID: t.deviceID)
        }
        #expect(throws: VaultError.authenticationFailed) {
            try Vault.open(in: t.directory, passphrase: t.passphrase, deviceSecret: SecretBytes(randomCount: 32), deviceID: t.deviceID)
        }
    }

    @Test func recoveryPhraseUnlocksAndForeignPhraseIsIdentified() throws {
        let t = try TestVault.make()
        _ = try t.vault.create(note("secret"), commit: true)
        t.vault.close()
        let viaRecovery = try Vault.open(in: t.directory, unlocking: .recoveryPhrase(t.recovery), deviceID: t.deviceID)
        #expect(try viaRecovery.allItems().count == 1)
        viaRecovery.close()
        #expect(throws: VaultError.recoveryKeyMismatch) {
            try Vault.open(in: t.directory, unlocking: .recoveryPhrase(.generate()), deviceID: t.deviceID)
        }
    }

    @Test func masterKeyUnlockIsVerified() throws {
        let t = try TestVault.make()
        let masterKey = t.vault.masterKeyCopy()
        t.vault.close()
        let vault = try Vault.open(in: t.directory, unlocking: .masterKey(masterKey), deviceID: t.deviceID)
        vault.close()
        #expect(throws: VaultError.authenticationFailed) {
            try Vault.open(in: t.directory, unlocking: .masterKey(SecretBytes(randomCount: 32)), deviceID: t.deviceID)
        }
    }

    @Test func changePassphraseAndForgetOldOne() throws {
        let t = try TestVault.make()
        let header = t.vault.header
        let newKey = try PassphraseKey.derive(passphrase: "new passphrase", deviceSecret: t.deviceSecret, kdf: fastKDF(), vaultID: header.vaultID)
        try t.vault.setPassphrase(newKey)
        t.vault.close()
        #expect(throws: VaultError.authenticationFailed) {
            try Vault.open(in: t.directory, passphrase: t.passphrase, deviceSecret: t.deviceSecret, deviceID: t.deviceID)
        }
        let vault = try Vault.open(in: t.directory, passphrase: "new passphrase", deviceSecret: t.deviceSecret, deviceID: t.deviceID)
        vault.close()
    }

    @Test func rotateRecoveryKey() throws {
        let t = try TestVault.make()
        #expect(t.vault.matches(t.recovery))
        let key = try PassphraseKey.derive(passphrase: t.passphrase, deviceSecret: t.deviceSecret, kdf: t.vault.header.kdf, vaultID: t.vault.vaultID)
        let newPhrase = try t.vault.rotateKeys(currentPassphraseKey: key)
        #expect(t.vault.matches(newPhrase))
        #expect(!t.vault.matches(t.recovery))
        t.vault.close()
        #expect(throws: VaultError.recoveryKeyMismatch) {
            try Vault.open(in: t.directory, unlocking: .recoveryPhrase(t.recovery), deviceID: t.deviceID)
        }
        try Vault.open(in: t.directory, unlocking: .recoveryPhrase(newPhrase), deviceID: t.deviceID).close()
    }

    @Test func weakenedHeaderParametersAreDetected() throws {
        // An attacker who lowers the Argon2id cost in the header must not get
        // a valid unlock: the parameters are bound to the wrapped key.
        let t = try TestVault.make()
        t.vault.close()
        let db = try SQLiteDatabase(url: Vault.databaseURL(in: t.directory), create: false)
        try db.run("UPDATE vault SET kdf_ops_limit = kdf_ops_limit + 1")
        db.close()
        #expect(throws: VaultError.authenticationFailed) {
            try Vault.open(in: t.directory, passphrase: t.passphrase, deviceSecret: t.deviceSecret, deviceID: t.deviceID)
        }
    }

    @Test func tamperedContentIsDetected() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("original"), commit: true)
        t.vault.close()
        let db = try SQLiteDatabase(url: Vault.databaseURL(in: t.directory), create: false)
        let row = try #require(try db.rows("SELECT content FROM revisions WHERE revision_id = ?", [.blob(item.currentRevisionID.data)]).first)
        var content = try #require(row[0].blob)
        content[content.count - 20] ^= 0x80
        try db.run("UPDATE revisions SET content = ? WHERE revision_id = ?", [.blob(content), .blob(item.currentRevisionID.data)])
        db.close()
        let vault = try Vault.open(in: t.directory, passphrase: t.passphrase, deviceSecret: t.deviceSecret, deviceID: t.deviceID)
        defer { vault.close() }
        #expect(throws: VaultError.authenticationFailed) { try vault.item(item.id) }
    }

    @Test func swappedRevisionsAreDetected() throws {
        // Moving one item's ciphertext onto another item fails authentication.
        let t = try TestVault.make()
        let a = try t.vault.create(note("A"), commit: true)
        let b = try t.vault.create(note("B"), commit: true)
        t.vault.close()
        let db = try SQLiteDatabase(url: Vault.databaseURL(in: t.directory), create: false)
        let rowA = try #require(try db.rows("SELECT wrapped_dek, content FROM revisions WHERE revision_id = ?", [.blob(a.currentRevisionID.data)]).first)
        try db.run("UPDATE revisions SET wrapped_dek = ?, content = ? WHERE revision_id = ?", [rowA[0], rowA[1], .blob(b.currentRevisionID.data)])
        db.close()
        let vault = try Vault.open(in: t.directory, passphrase: t.passphrase, deviceSecret: t.deviceSecret, deviceID: t.deviceID)
        defer { vault.close() }
        #expect(throws: VaultError.authenticationFailed) { try vault.item(b.id) }
        #expect(try vault.item(a.id).note?.text == "A")
    }

    @Test func repointedHeadIsDetected() throws {
        // Pointing item B's head at item A's revision must not show A's text as B.
        let t = try TestVault.make()
        let a = try t.vault.create(note("A secret"), commit: true)
        let b = try t.vault.create(note("B"), commit: true)
        t.vault.close()
        let db = try SQLiteDatabase(url: Vault.databaseURL(in: t.directory), create: false)
        try db.run("UPDATE items SET head_revision_id = ? WHERE item_id = ?", [.blob(a.currentRevisionID.data), .blob(b.id.data)])
        db.close()
        let vault = try Vault.open(in: t.directory, passphrase: t.passphrase, deviceSecret: t.deviceSecret, deviceID: t.deviceID)
        defer { vault.close() }
        #expect(throws: VaultError.self) { try vault.item(b.id) }
        #expect(throws: VaultError.self) { try vault.allItems() }
    }

    @Test func refusesToOverwriteExistingVault() throws {
        let t = try TestVault.make()
        let key = try PassphraseKey.derive(passphrase: "x", deviceSecret: t.deviceSecret, kdf: fastKDF(), vaultID: UUID())
        #expect(throws: VaultError.self) {
            try Vault.create(in: t.directory, passphraseKey: key, recoveryPhrase: .generate(), deviceID: t.deviceID)
        }
    }
}

@Suite struct VaultItemTests {
    @Test func draftsGetFreshRevisionIDsAndAreNotHistory() throws {
        let t = try TestVault.make()
        let vault = t.vault
        let created = try vault.create(note("v1"), commit: true)
        let draft1 = try vault.saveDraft(created.id, note("v2 draft a"))
        let draft2 = try vault.saveDraft(created.id, note("v2 draft b"))
        #expect(draft1.currentRevisionID != draft2.currentRevisionID)
        #expect(try vault.item(created.id).note?.text == "v2 draft b")
        #expect(try vault.item(created.id).hasUncommittedDraft)

        // Only the head and the single live draft exist.
        let beforeCommit = try vault.revisions(of: created.id)
        #expect(beforeCommit.count == 2)
        #expect(beforeCommit.filter { !$0.committed }.map(\.revisionID) == [draft2.currentRevisionID])

        try vault.commitDraft(created.id)
        let history = try vault.revisions(of: created.id)
        #expect(history.filter { !$0.committed }.isEmpty)
        #expect(history.first?.revisionID == draft2.currentRevisionID)
        #expect(history.first?.parentRevisionID == created.currentRevisionID)
        #expect(history.first?.deviceID == t.deviceID)
        #expect(try vault.content(of: created.id, revision: created.currentRevisionID) == note("v1"))
        #expect(try !vault.item(created.id).hasUncommittedDraft)
    }

    @Test func uncommittedItemsCanBeDiscardedCommittedCannot() throws {
        let t = try TestVault.make()
        let draftOnly = try t.vault.create(note(""), commit: false)
        try t.vault.discardUncommitted(draftOnly.id)
        #expect(throws: VaultError.self) { try t.vault.item(draftOnly.id) }

        let committed = try t.vault.create(note("keep"), commit: true)
        #expect(throws: VaultError.self) { try t.vault.discardUncommitted(committed.id) }
    }

    @Test func deleteKeepsHistoryButHidesItem() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("x"), commit: true)
        try t.vault.saveDraft(item.id, note("y"))
        try t.vault.delete(item.id)
        #expect(try t.vault.allItems().isEmpty)
        #expect(try t.vault.revisions(of: item.id).count == 2)
        #expect(try t.vault.revisions(of: item.id).filter { !$0.committed }.isEmpty)
    }

    @Test func foldersAndNotes() throws {
        let t = try TestVault.make()
        let folder = try t.vault.create(topic("Travel"), commit: true)
        let inFolder = try t.vault.create(note("Passport", topic: folder.id), commit: true)
        try t.vault.update(folder.id, topic("Trips", at: 2))
        let items = try t.vault.allItems()
        #expect(items.count == 2)
        #expect(items.first { $0.id == folder.id }?.topic?.name == "Trips")
        #expect(items.first { $0.id == inFolder.id }?.note?.topicIDs == [folder.id])
    }

    @Test func unicodeAndLargeNotesRoundTrip() throws {
        let t = try TestVault.make()
        let text = "Ünïcödé 🔐 日本語\n" + String(repeating: "lorem ipsum ", count: 20_000)
        let item = try t.vault.create(note(text), commit: true)
        let reopened = try t.reopen()
        defer { reopened.close() }
        #expect(try reopened.item(item.id).note?.text == text)
    }

    @Test func titleAndPreview() {
        let content = NoteContent(text: "\n  # Groceries \nmilk\n\neggs", createdMs: 0, modifiedMs: 0)
        #expect(content.title == "Groceries")
        #expect(content.preview == "milk eggs")
    }

    @Test func pruneRevisionsKeepsHead() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("0"), commit: true)
        for index in 1 ... 5 {
            try t.vault.saveDraft(item.id, note("\(index)"))
            try t.vault.commitDraft(item.id)
        }
        let removed = try t.vault.pruneRevisions(policy: RetentionPolicy(fullHistoryDays: 0, maximumRevisions: 2),
                                                 nowMs: HybridLogicalClock.currentMilliseconds() + 1_000)
        #expect(removed == 4)
        #expect(try t.vault.item(item.id).note?.text == "5")
    }
}

@Suite struct RetentionAndClockTests {
    let day: UInt64 = 86_400_000

    @Test func keepsRecentAllAndOneOlderPerDay() {
        let now: UInt64 = 100 * day
        var revisions = [(id: UUID, hlc: HLCTimestamp)]()
        // 3 revisions per day for the last 10 days.
        for dayOffset in 0 ..< 10 {
            for hour in 0 ..< 3 {
                let ms = now - UInt64(dayOffset) * day - UInt64(hour) * 3_600_000 - 1
                revisions.append((UUID(), HLCTimestamp(milliseconds: ms, counter: 0)))
            }
        }
        let head = revisions[0].id
        let pruned = RetentionPolicy.standard.revisionsToPrune(revisions, head: head, nowMs: now)
        let kept = revisions.filter { !pruned.contains($0.id) }
        // Days 0-6 keep everything inside the 7-day window (21, minus the part of
        // day 7's revisions that fall just inside), older days keep one each.
        #expect(kept.contains { $0.id == head })
        let olderKept = kept.filter { $0.hlc.milliseconds < now - 7 * day }
        let olderDays = Set(olderKept.map { $0.hlc.milliseconds / day })
        #expect(olderKept.count == olderDays.count)
    }

    @Test func capsTotalAndAlwaysKeepsHead() {
        let now: UInt64 = 10 * day
        let revisions = (0 ..< 150).map { (id: UUID(), hlc: HLCTimestamp(milliseconds: now - UInt64($0) * 1000, counter: 0)) }
        let pruned = RetentionPolicy.standard.revisionsToPrune(revisions, head: revisions[0].id, nowMs: now)
        #expect(revisions.count - pruned.count == 100)
        #expect(!pruned.contains(revisions[0].id))
    }

    @Test func clockIsMonotonic() {
        var clock = HybridLogicalClock()
        let a = clock.now(wallClockMs: 1000)
        let b = clock.now(wallClockMs: 900)
        let c = clock.now(wallClockMs: 1000)
        let d = clock.now(wallClockMs: 2000)
        #expect(a < b && b < c && c < d)
        #expect(d == HLCTimestamp(milliseconds: 2000, counter: 0))
        clock.observe(HLCTimestamp(milliseconds: 5000, counter: 3))
        #expect(clock.now(wallClockMs: 2001) == HLCTimestamp(milliseconds: 5000, counter: 4))
    }
}

@Suite struct UnlockBackoffTests {
    @Test func freeAttemptsThenGrowingDelays() {
        var backoff = UnlockBackoff()
        let start: UInt64 = 1_000_000
        for attempt in 1 ... UnlockBackoff.freeAttempts {
            backoff.recordFailure(nowMs: start)
            #expect(backoff.secondsRemaining(nowMs: start) == 0, "attempt \(attempt)")
        }
        backoff.recordFailure(nowMs: start)
        #expect(backoff.secondsRemaining(nowMs: start) == 30)
        #expect(backoff.secondsRemaining(nowMs: start + 29_500) == 1)
        #expect(backoff.secondsRemaining(nowMs: start + 30_000) == 0)
        // Moving the clock backwards doesn't help.
        #expect(backoff.secondsRemaining(nowMs: start - 10_000) == 30)
        for _ in 0 ..< 10 { backoff.recordFailure(nowMs: start) }
        #expect(backoff.secondsRemaining(nowMs: start) == 3600)
        backoff.reset()
        #expect(backoff.secondsRemaining(nowMs: start) == 0)
    }

    @Test func passphraseCheck() throws {
        let t = try TestVault.make()
        let header = t.vault.header
        let right = try PassphraseKey.derive(passphrase: t.passphrase, deviceSecret: t.deviceSecret, kdf: header.kdf, vaultID: header.vaultID)
        let wrong = try PassphraseKey.derive(passphrase: "nope", deviceSecret: t.deviceSecret, kdf: header.kdf, vaultID: header.vaultID)
        #expect(t.vault.checkPassphraseKey(right.kek))
        #expect(!t.vault.checkPassphraseKey(wrong.kek))
    }
}

@Suite struct ForwardCompatibilityTests {
    /// A vault touched by a newer version may contain item types this version
    /// doesn't know. They're skipped everywhere instead of breaking the vault.
    @Test func unknownItemTypesAreSkipped() throws {
        let t = try TestVault.make()
        let known = try t.vault.create(note("known"), commit: true)
        try t.vault.saveDraft(known.id, note("known, edited"))
        t.vault.close()
        let db = try SQLiteDatabase(url: Vault.databaseURL(in: t.directory), create: false)
        let space = try #require(try db.rows("SELECT space_id FROM space_keys").first?[0])
        let futureID = UUID(), futureRevision = UUID()
        try db.run("INSERT INTO items (item_id, space_id, item_type, head_revision_id, draft_revision_id, deleted, updated_hlc) VALUES (?, ?, 9, ?, ?, 0, 1)",
                   [.blob(futureID.data), space, .blob(futureRevision.data), .blob(UUID().data)])
        try db.run("INSERT INTO revisions (revision_id, item_id, parent_revision_id, device_id, hlc, committed, key_epoch, wrapped_dek, content) VALUES (?, ?, NULL, ?, 1, 1, 1, X'00', X'00')",
                   [.blob(futureRevision.data), .blob(futureID.data), .blob(UUID().data)])
        db.close()

        let vault = try t.reopen()
        defer { vault.close() }
        #expect(try vault.allItems().map(\.id) == [known.id])
        _ = try vault.pruneRevisions()
        try vault.commitAllDrafts()
        let root = temporaryDirectory("backup")
        _ = try BackupWriter.write(try vault.backupSnapshot(), toDirectory: root)
        let contents = try BackupReader(directory: root).unlock(t.recovery).contents()
        #expect(try contents.currentItems().compactMap(\.note?.text) == ["known, edited"])
    }
}
