// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import VaultCore

/// Writes an encrypted attachment and returns the note content that refers to it.
func attach(_ data: Data, name: String, to content: NoteContent, in vault: Vault,
            thumbnail: Data? = nil) throws -> (content: NoteContent, blobs: [BlobRecord]) {
    let key = SecretBytes(randomCount: 32)
    let record = try BlobFiles.write(data, key: key, in: vault.directory)
    var blobs = [record]
    var thumb: NoteAttachment.Thumbnail?
    if let thumbnail {
        let thumbKey = SecretBytes(randomCount: 32)
        let thumbRecord = try BlobFiles.write(thumbnail, key: thumbKey, in: vault.directory)
        blobs.append(thumbRecord)
        thumb = .init(id: thumbRecord.id, key: thumbKey.withUnsafeBytes { Data($0) })
    }
    var updated = content
    updated.attachments.append(NoteAttachment(id: record.id, name: name, type: "public.data", size: Int64(data.count),
                                          key: key.withUnsafeBytes { Data($0) }, createdMs: 1, thumbnail: thumb))
    return (updated, blobs)
}

func noteContent(_ item: Item) -> NoteContent { item.note! }

@Suite struct AttachmentVaultTests {
    @Test func attachReadBackAndReopen() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("Receipts"), commit: true)
        let file = Sodium.randomData(count: 200_000)
        let (content, blobs) = try attach(file, name: "scan.pdf", to: noteContent(item), in: t.vault, thumbnail: Data("thumb".utf8))
        try t.vault.update(item.id, .note(content), adding: blobs)

        let stored = try t.vault.item(item.id).note!
        #expect(stored.attachments.count == 1)
        let attachment = stored.attachments[0]
        let key = SecretBytes(copying: attachment.key)
        #expect(try BlobFiles.read(attachment.id, key: key, in: t.vault.directory) == file)
        #expect(try BlobFiles.read(attachment.thumbnail!.id, key: SecretBytes(copying: attachment.thumbnail!.key),
                                   in: t.vault.directory) == Data("thumb".utf8))
        // The file on disk is padded ciphertext, not the plaintext.
        let onDisk = try Data(contentsOf: BlobFiles.url(attachment.id, in: t.vault.directory))
        #expect(onDisk.count == BlobCipher.sealedLength(forPlaintextLength: file.count))
        #expect(onDisk.range(of: file.prefix(64)) == nil)

        let reopened = try t.reopen()
        defer { reopened.close() }
        #expect(try reopened.item(item.id).note?.attachments == stored.attachments)
        #expect(try Set(reopened.blobRecords()) == Set(blobs))
    }

    @Test func unrecordedBlobsCantBeReferenced() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("x"), commit: true)
        let (content, _) = try attach(Data("file".utf8), name: "a.txt", to: noteContent(item), in: t.vault)
        // Saving content that refers to a blob that was never recorded fails.
        #expect(throws: VaultError.self) { try t.vault.update(item.id, .note(content)) }
        #expect(throws: VaultError.self) { try t.vault.update(item.id, .note(content), adding: [BlobRecord(id: UUID(), byteCount: 1, hash: Data(count: 32))]) }
    }

    @Test func historyKeepsFilesAliveUntilErased() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note("Trip"), commit: true)
        let (withFile, blobs) = try attach(Data("ticket".utf8), name: "ticket.txt", to: noteContent(item), in: t.vault)
        try t.vault.update(item.id, .note(withFile), adding: blobs)
        let url = BlobFiles.url(blobs[0].id, in: t.vault.directory)

        // Removing the attachment keeps the file: an older version uses it.
        var without = withFile
        without.attachments = []
        try t.vault.update(item.id, .note(without))
        #expect(try t.vault.collectGarbage() == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))

        // Once the note is erased, no revision uses it, and it's deleted.
        try t.vault.delete(item.id)
        try t.vault.erase(item.id)
        #expect(try t.vault.collectGarbage(excluding: [blobs[0].id]) == 0, "a running backup's blobs are protected")
        #expect(try t.vault.collectGarbage() == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(try t.vault.blobRecords().isEmpty)
    }

    @Test func unrecordedFilesAreCollectedOnlyAfterTheGracePeriod() throws {
        let t = try TestVault.make()
        let record = try BlobFiles.write(Data("orphan".utf8), key: SecretBytes(randomCount: 32), in: t.vault.directory)
        let url = BlobFiles.url(record.id, in: t.vault.directory)
        #expect(try t.vault.collectGarbage() == 0)
        #expect(FileManager.default.fileExists(atPath: url.path))
        let later = HybridLogicalClock.currentMilliseconds() + 2 * 3_600_000
        #expect(try t.vault.collectGarbage(nowMs: later) == 1)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func discardingANewNoteDropsItsReferences() throws {
        let t = try TestVault.make()
        let item = try t.vault.create(note(""), commit: false)
        let (content, blobs) = try attach(Data("x".utf8), name: "x.txt", to: noteContent(item), in: t.vault)
        try t.vault.update(item.id, .note(content), adding: blobs)
        try t.vault.delete(item.id)
        try t.vault.erase(item.id)
        #expect(try t.vault.collectGarbage() == 1)
    }

    @Test func tooLargeFilesAreRefused() throws {
        let t = try TestVault.make()
        #expect(throws: VaultError.self) {
            try BlobFiles.write(length: BlobFiles.maximumPlaintextLength + 1, key: SecretBytes(randomCount: 32),
                                in: t.vault.directory) { _ in Data() }
        }
    }

    @Test func payloadsWithBadKeysAreRejected() throws {
        let json = #"{"v":3,"text":"x","topics":[],"properties":[],"tags":[],"pinned":false,"created":1,"modified":1,"attachments":[{"id":"00000000-0000-4000-8000-000000000001","name":"a","type":"public.data","size":1,"key":"AAAA","created":1}]}"#
        #expect(throws: VaultError.self) { try ItemContent.decode(Data(json.utf8), type: .note) }
    }
}

@Suite struct SchemaMigrationTests {
    @Test(arguments: FixtureTests.versions.filter { $0 != "v3" })
    func olderVaultsMigrateOnOpenButNotOnReadHeader(version: String) throws {
        let fixture = try FixtureTests.manifest(version)
        let directory = temporaryDirectory("migrate")
        try FileManager.default.copyItem(at: FixtureTests.fixturesDirectory(version).appendingPathComponent("vault"), to: directory)
        let db = try SQLiteDatabase(url: Vault.databaseURL(in: directory), create: false)
        #expect(try db.userVersion == 1)
        db.close()

        _ = try Vault.readHeader(in: directory)
        let check = try SQLiteDatabase(url: Vault.databaseURL(in: directory), create: false)
        #expect(try check.userVersion == 1, "reading the header doesn't migrate")
        check.close()

        let vault = try Vault.open(in: directory, passphrase: fixture.passphrase,
                                   deviceSecret: SecretBytes(copying: Data(hexString: fixture.deviceSecretHex)!), deviceID: fixture.deviceID)
        defer { vault.close() }
        #expect(try vault.blobRecords().isEmpty)
        // Attachments work in the migrated vault.
        let item = try vault.create(note("New"), commit: true)
        let (content, blobs) = try attach(Data("after migration".utf8), name: "a.txt", to: noteContent(item), in: vault)
        try vault.update(item.id, .note(content), adding: blobs)
        #expect(try vault.item(item.id).note?.attachments.count == 1)
        let after = try SQLiteDatabase(url: Vault.databaseURL(in: directory), create: false)
        #expect(try after.userVersion == 2)
        after.close()
    }

    @Test func aWrongKeyDoesntMigrate() throws {
        let fixture = try FixtureTests.manifest("v2")
        let directory = temporaryDirectory("migrate")
        try FileManager.default.copyItem(at: FixtureTests.fixturesDirectory("v2").appendingPathComponent("vault"), to: directory)
        #expect(throws: VaultError.authenticationFailed) {
            try Vault.open(in: directory, passphrase: "wrong", deviceSecret: SecretBytes(copying: Data(hexString: fixture.deviceSecretHex)!),
                           deviceID: fixture.deviceID)
        }
        let db = try SQLiteDatabase(url: Vault.databaseURL(in: directory), create: false)
        #expect(try db.userVersion == 1)
        db.close()
    }
}

@Suite struct AttachmentBackupTests {
    func vaultWithAttachment(size: Int = 150_000) throws -> (TestVault, Item, Data) {
        let t = try TestVault.make()
        let item = try t.vault.create(note("Lease"), commit: true)
        let file = Sodium.randomData(count: size)
        let (content, blobs) = try attach(file, name: "lease.pdf", to: noteContent(item), in: t.vault, thumbnail: Data("t".utf8))
        let updated = try t.vault.update(item.id, .note(content), adding: blobs)
        return (t, updated, file)
    }

    @Test func folderBackupRestoreAndVerify() throws {
        let (t, item, file) = try vaultWithAttachment()
        let root = temporaryDirectory("backup")
        let first = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        #expect(first.blobsWritten == 2)
        #expect(try DirectoryBackupStore(root: root).blobIDs().count == 2)

        // A second backup reuses the intact copies.
        _ = try t.vault.create(note("Another"), commit: true)
        let second = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        #expect(second.blobsWritten == 0)

        let backup = try BackupReader(directory: root).unlock(t.recovery)
        #expect(backup.verify().allHealthy)

        // Restore into a new vault: the attachment comes back, byte for byte.
        let restoredDirectory = temporaryDirectory("restored")
        let key = try PassphraseKey.derive(passphrase: "new", deviceSecret: SecretBytes(randomCount: 32), kdf: fastKDF(), vaultID: t.vault.vaultID)
        let restored = try Vault.restore(from: try backup.contents(), in: restoredDirectory, passphraseKey: key, deviceID: UUID())
        defer { restored.close() }
        let attachment = try restored.item(item.id).note!.attachments[0]
        #expect(try BlobFiles.read(attachment.id, key: SecretBytes(copying: attachment.key), in: restoredDirectory) == file)
        #expect(try restored.blobRecords().count == 2)
        // The restored vault keeps its references, so nothing is collected.
        #expect(try restored.collectGarbage(nowMs: HybridLogicalClock.currentMilliseconds() + 10 * 3_600_000) == 0)
    }

    @Test func damagedOrMissingFilesAreRewrittenAndReported() throws {
        let (t, item, _) = try vaultWithAttachment()
        let root = temporaryDirectory("backup")
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        let store = DirectoryBackupStore(root: root)
        let id = item.note!.attachments[0].id

        // Damage the backup copy: Verify reports it, and the next backup replaces it.
        var damaged = try Data(contentsOf: store.blobURL(id))
        damaged[100] ^= 1
        try damaged.write(to: store.blobURL(id))
        let report = try BackupReader(directory: root).unlock(t.recovery).verify()
        #expect(!report.latestIsHealthy)
        #expect(report.latest?.problems.contains { $0.contains("is damaged") } == true)
        // Restoring from it fails, and leaves nothing behind.
        let target = temporaryDirectory("restore")
        let key = try PassphraseKey.derive(passphrase: "p", deviceSecret: SecretBytes(randomCount: 32), kdf: fastKDF(), vaultID: t.vault.vaultID)
        #expect(throws: VaultError.self) {
            try Vault.restore(from: try BackupReader(directory: root).unlock(t.recovery).contents(), in: target, passphraseKey: key, deviceID: UUID())
        }
        #expect(!Vault.exists(in: target))
        #expect(!FileManager.default.fileExists(atPath: BlobFiles.directory(in: target).path))
        let repaired = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        #expect(repaired.blobsWritten == 1)
        #expect(try BackupReader(directory: root).unlock(t.recovery).verify().latestIsHealthy)

        // A missing copy is reported, then written again.
        try FileManager.default.removeItem(at: store.blobURL(id))
        #expect(try BackupReader(directory: root).unlock(t.recovery).verify().latest?.problems.contains { $0.contains("Missing attachment") } == true)
        #expect(try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root).blobsWritten == 1)
    }

    @Test func anEvictedCopyListedInTheNewestManifestIsReused() throws {
        let (t, item, _) = try vaultWithAttachment()
        let root = temporaryDirectory("backup")
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        let store = DirectoryBackupStore(root: root)
        let id = item.note!.attachments[0].id
        // iCloud Drive evicted it: only ".<name>.icloud" is left.
        try FileManager.default.moveItem(at: store.blobURL(id), to: DirectoryBackupStore.placeholderURL(for: store.blobURL(id)))
        #expect(try store.blobIDs().contains(id))
        _ = try t.vault.create(note("Edit"), commit: true)
        let result = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root)
        #expect(result.blobsWritten == 0, "not uploaded again")
        #expect(store.isBlobEvicted(id))
    }

    @Test func unusedBackupCopiesAreCollectedAfterRetention() throws {
        let (t, item, _) = try vaultWithAttachment()
        let root = temporaryDirectory("backup")
        let now = HybridLogicalClock.currentMilliseconds()
        _ = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root, retainGenerations: 1, nowMs: now)
        var content = item.note!
        content.attachments = []
        try t.vault.update(item.id, .note(content))
        try t.vault.delete(item.id)
        try t.vault.erase(item.id)
        // Two days later, with only the newest generation kept, the copies go.
        let later = now + 2 * 86_400_000
        let result = try BackupWriter.write(try t.vault.backupSnapshot(), toDirectory: root, retainGenerations: 1, nowMs: later)
        #expect(result.blobsRemoved == 2)
        #expect(try DirectoryBackupStore(root: root).blobIDs().isEmpty)
    }

    @Test func archivesStreamAttachmentsBothWays() throws {
        let (t, item, file) = try vaultWithAttachment(size: 300_000)
        let url = temporaryDirectory("archive").appendingPathExtension("darkoarchive")
        try BackupWriter.writeArchive(try t.vault.backupSnapshot(), toFile: url)
        #expect(throws: VaultError.self) { try BackupWriter.writeArchive(try t.vault.backupSnapshot(), toFile: url) }

        let backup = try BackupReader(url: url).unlock(t.recovery)
        #expect(backup.verify().allHealthy)
        let contents = try backup.contents()
        let attachment = item.note!.attachments[0]
        var out = Data()
        try contents.decryptAttachment(id: attachment.id, key: attachment.key) { out.append($0) }
        #expect(out == file)

        // In memory too, and truncation is detected.
        let data = try BackupWriter.archive(try t.vault.backupSnapshot())
        #expect(try BackupReader(archive: data).unlock(t.recovery).verify().allHealthy)
        #expect(throws: VaultError.self) { try BackupReader(archive: data.dropLast(10)) }
        #expect(throws: VaultError.self) { try BackupReader(archive: data + Data([0])) }
    }

    @Test func aNoteWhoseAttachmentIsMissingFromTheManifestIsReported() throws {
        let (t, _, _) = try vaultWithAttachment()
        let root = temporaryDirectory("backup")
        let snapshot = try t.vault.backupSnapshot()
        // A writer that left the attachments out of the manifest.
        let stripped = BackupSnapshot(vaultID: snapshot.vaultID, deviceID: snapshot.deviceID, recoveryKeyID: snapshot.recoveryKeyID,
                                      recoveryWrappedVMK: snapshot.recoveryWrappedVMK, backupKey: snapshot.backupKey,
                                      spaceKeys: snapshot.spaceKeys, items: snapshot.items, revisions: snapshot.revisions,
                                      blobs: [], revisionBlobs: [:], blobsDirectory: snapshot.blobsDirectory)
        _ = try BackupWriter.write(stripped, toDirectory: root)
        let report = try BackupReader(directory: root).unlock(t.recovery).verify()
        #expect(report.latest?.problems.contains { $0.contains("missing from this backup") } == true)
    }
}

@Suite struct AttachmentExportTests {
    func attachment(_ name: String) -> NoteAttachment {
        NoteAttachment(id: UUID(), name: name, type: "public.data", size: 1, key: Data(count: 32), createdMs: 1)
    }

    @Test func attachmentsGoNextToSubNotesWithUniqueSafeNames() {
        let parentID = UUID()
        let parent = Item(id: parentID, type: .note, content: .note(NoteContent(
            text: "Acme deal", createdMs: 1, modifiedMs: 1,
            attachments: [attachment("photo.JPG"), attachment("photo.jpg"), attachment("../../etc/passwd"),
                          attachment(".hidden"), attachment("Q3 earnings.md")])),
            currentRevisionID: UUID(), hasUncommittedDraft: false)
        let child = Item(id: UUID(), type: .note, content: .note(NoteContent(text: "Q3 earnings", parentID: parentID, createdMs: 2, modifiedMs: 2)),
                         currentRevisionID: UUID(), hasUncommittedDraft: false)
        let export = MarkdownExport.export(from: [parent, child])
        let paths = export.attachments.map(\.path)
        #expect(paths.count == 5)
        #expect(Array(paths[0 ... 1]) == ["Acme deal/photo.jpg", "Acme deal/photo (2).jpg"])
        // "../../etc/passwd" stays inside the note's folder, as one plain name.
        let escaped = String(paths[2].dropFirst("Acme deal/".count))
        #expect(paths[2].hasPrefix("Acme deal/") && !escaped.contains("/") && !escaped.hasPrefix("."), "\(escaped)")
        #expect(Array(paths[3 ... 4]) == ["Acme deal/hidden", "Acme deal/Q3 earnings.md"])
        // The sub-note doesn't overwrite the attachment that has its name.
        #expect(export.files.map(\.path).contains("Acme deal/Q3 earnings (2).md"))
        let front = export.files.first { $0.path == "Acme deal.md" }!.contents
        #expect(front.contains(#"attachments: ["Acme deal/photo.jpg", "Acme deal/photo (2).jpg""#))
        for path in paths { #expect(!path.contains("/../") && !path.hasPrefix("/")) }
    }
}

@Suite struct ImageToolsTests {
    /// A real JPEG with an EXIF GPS dictionary and XMP exif:GPS tags.
    func photoWithLocation() throws -> Data {
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = context.makeImage()!
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)!
        let metadata = CGImageMetadataCreateMutable()
        #expect(CGImageMetadataSetValueWithPath(metadata, nil, "exif:GPSLatitude" as CFString, "40,26.767N" as CFString))
        #expect(CGImageMetadataSetValueWithPath(metadata, nil, "exif:GPSLongitude" as CFString, "79,58.933W" as CFString))
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 40.446, kCGImagePropertyGPSLatitudeRef: "N",
                                            kCGImagePropertyGPSLongitude: 79.982, kCGImagePropertyGPSLongitudeRef: "W"],
            kCGImagePropertyOrientation: 6,
        ]
        CGImageDestinationAddImageAndMetadata(destination, image, metadata, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @Test func locationIsRemovedFromExifAndXmp() throws {
        let photo = try photoWithLocation()
        #expect(ImageTools.hasLocation(photo))
        let cleaned = try ImageTools.removingLocation(from: photo)
        #expect(!ImageTools.hasLocation(cleaned))
        #expect(ImageTools.pixelSize(cleaned)! == (48, 64), "still the same picture, still turned upright")
        // Without a location, nothing changes.
        #expect(try ImageTools.removingLocation(from: cleaned) == cleaned)
    }

    @Test func reencodingAlsoDropsTheLocation() throws {
        let source = CGImageSourceCreateWithData(try photoWithLocation() as CFData, nil)!
        let reencoded = try ImageTools.reencodeWithoutMetadata(source)
        #expect(!ImageTools.hasLocation(reencoded))
        #expect(ImageTools.pixelSize(reencoded)! == (48, 64))
    }

    @Test func thumbnailsHaveNoMetadata() throws {
        let thumbnail = try #require(ImageTools.thumbnail(ofImage: try photoWithLocation(), maxPixelSize: 32))
        #expect(!ImageTools.hasLocation(thumbnail))
        #expect(max(ImageTools.pixelSize(thumbnail)!.width, ImageTools.pixelSize(thumbnail)!.height) == 32)
    }

    @Test func pdfThumbnail() throws {
        let output = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 300)
        let consumer = CGDataConsumer(data: output)!
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)!
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 20, y: 20, width: 100, height: 100))
        context.endPDFPage()
        context.closePDF()
        let thumbnail = try #require(ImageTools.thumbnail(ofPDF: output as Data, maxPixelSize: 90))
        #expect(ImageTools.pixelSize(thumbnail)! == (60, 90))
    }
}
