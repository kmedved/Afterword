// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import VaultCore

@Suite struct RecentlyDeletedTests {
    @Test func deletedItemsCanBeListedAndRestored() throws {
        let t = try TestVault.make()
        let kept = try t.vault.create(note("Keep"), commit: true)
        let gone = try t.vault.create(note("Groceries\nmilk"), commit: true)
        try t.vault.saveDraft(gone.id, note("Groceries\nmilk, eggs"))
        try t.vault.delete(gone.id)

        let deleted = try t.vault.deletedItems()
        #expect(deleted.map(\.id) == [gone.id])
        // Deleting commits the draft, so the newest text is what comes back.
        #expect(deleted.first?.item.note?.text == "Groceries\nmilk, eggs")
        #expect(try t.vault.allItems().map(\.id) == [kept.id])

        try t.vault.restoreDeleted(gone.id)
        #expect(try t.vault.deletedItems().isEmpty)
        #expect(try t.vault.item(gone.id).note?.text == "Groceries\nmilk, eggs")
        #expect(try t.vault.revisions(of: gone.id).count == 2)
        #expect(throws: VaultError.self) { try t.vault.restoreDeleted(kept.id) }
    }

    @Test func newestDeletionComesFirst() throws {
        let t = try TestVault.make()
        let first = try t.vault.create(note("First"), commit: true)
        let second = try t.vault.create(note("Second"), commit: true)
        try t.vault.delete(first.id)
        try t.vault.delete(second.id)
        let deleted = try t.vault.deletedItems()
        #expect(deleted.map(\.id) == [second.id, first.id])
        #expect(deleted[0].deletedAt > deleted[1].deletedAt)
    }

    @Test func eraseRemovesEveryRevisionAndKeepsABareTombstone() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("Secret plan"), commit: true)
        try t.vault.update(item.id, note("Secret plan v2"))
        #expect(throws: VaultError.self) { try t.vault.erase(item.id) }   // not deleted yet

        try t.vault.delete(item.id)
        try t.vault.erase(item.id)
        #expect(try t.vault.revisions(of: item.id).isEmpty)
        #expect(try t.vault.deletedItems().isEmpty)
        #expect(throws: VaultError.self) { try t.vault.item(item.id) }
        #expect(throws: VaultError.self) { try t.vault.restoreDeleted(item.id) }

        // The tombstone survives reopening and stays out of everything.
        let reopened = try t.reopen()
        defer { reopened.close() }
        #expect(try reopened.allItems().isEmpty)
        #expect(try reopened.deletedItems().isEmpty)
        #expect(try reopened.pruneRevisions() == 0)
    }

    @Test func erasedContentIsGoneFromTheDatabaseFile() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("Erase me"), commit: true)
        try t.vault.delete(item.id)
        let ciphertexts = try t.vault.backupSnapshot().revisions.filter { $0.itemID == item.id }.map(\.content)
        #expect(ciphertexts.count == 1)
        // Control: before erasing, the ciphertext is in the file.
        t.vault.checkpoint()
        let before = try Data(contentsOf: Vault.databaseURL(in: t.directory))
        #expect(before.range(of: ciphertexts[0].prefix(32)) != nil)

        try t.vault.erase(item.id)
        t.vault.close()   // checkpoints the WAL into the main file
        let file = try Data(contentsOf: Vault.databaseURL(in: t.directory))
        for ciphertext in ciphertexts {
            // A 32-byte slice is enough to identify the ciphertext.
            #expect(file.range(of: ciphertext.prefix(32)) == nil)
        }
    }

    @Test func backupsKeepDeletedItemsButNotErasedOnes() throws {
        let t = try TestVault.make()
        let deleted = try t.vault.create(note("Deleted"), commit: true)
        let erased = try t.vault.create(note("Erased"), commit: true)
        try t.vault.delete(deleted.id)
        try t.vault.delete(erased.id)
        try t.vault.erase(erased.id)
        let before = t.vault.latestChange

        let snapshot = try t.vault.backupSnapshot()
        #expect(snapshot.items.map(\.itemID) == [deleted.id])
        #expect(snapshot.items.first?.deleted == true)
        #expect(!snapshot.revisions.contains { $0.itemID == erased.id })

        // Erasing counts as a change, so the next backup runs.
        let another = try t.vault.create(note("Another"), commit: true)
        try t.vault.delete(another.id)
        try t.vault.erase(another.id)
        #expect(try t.vault.hasChanges(since: before))
    }

    @Test func eraseDeletedOnlyTouchesItemsDeletedBeforeTheCutoff() throws {
        let t = try TestVault.make()
        let live = try t.vault.create(note("Live"), commit: true)
        let old = try t.vault.create(note("Old"), commit: true)
        try t.vault.delete(old.id)

        #expect(try t.vault.eraseDeleted(before: 0) == 0)
        #expect(try t.vault.deletedItems().count == 1)

        let later = HybridLogicalClock.currentMilliseconds() + 60_000
        #expect(try t.vault.eraseDeleted(before: later) == 1)
        #expect(try t.vault.deletedItems().isEmpty)
        #expect(try t.vault.revisions(of: old.id).isEmpty)
        #expect(try t.vault.item(live.id).note?.text == "Live")
        // Already erased: nothing left to do.
        #expect(try t.vault.eraseDeleted(before: later) == 0)
    }
}
