// SPDX-License-Identifier: GPL-3.0-or-later

import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import VaultCore

/// Committed sample data that every future version must still open.
///
/// `Fixtures/v1` was produced by `generateFixtures` below and is never edited
/// by hand. If a format change makes these tests fail, the change is
/// incompatible: add a migration, never regenerate v1. To create fixtures for
/// a new format version (the directory must not exist yet), run
///
///     DARKO_WRITE_FIXTURES=v2 swift test --filter generateFixtures
struct FixtureManifest: Codable {
    let passphrase: String
    let deviceSecretHex: String
    let deviceID: UUID
    let recoveryPhrase: String
    let vaultID: UUID
    let currentNotes: [String]
    let folders: [String]
    let draftText: String
    let backupGenerations: [String: [String]]
    let archiveNotes: [String]
    /// v3: attachment name → BLAKE2b-256 (hex) of its plaintext.
    var attachments: [String: String]?

    enum CodingKeys: String, CodingKey {
        case passphrase, deviceSecretHex = "device_secret_hex", deviceID = "device_id", recoveryPhrase = "recovery_phrase"
        case vaultID = "vault_id", currentNotes = "current_notes", folders, draftText = "draft_text"
        case backupGenerations = "backup_generations", archiveNotes = "archive_notes", attachments
    }
}

@Suite struct FixtureTests {
    /// Every committed fixture version. Each must keep opening forever.
    static let versions = ["v1", "v2", "v3"]

    static func fixturesDirectory(_ version: String = "v1") -> URL {
        Bundle.module.url(forResource: "Fixtures", withExtension: nil)!.appendingPathComponent(version)
    }

    static var fixturesDirectory: URL { fixturesDirectory("v1") }

    static func manifest(_ version: String = "v1") throws -> FixtureManifest {
        try JSONDecoder().decode(FixtureManifest.self, from: Data(contentsOf: fixturesDirectory(version).appendingPathComponent("fixture.json")))
    }

    /// Copies the fixture vault so the test never modifies the committed file.
    static func copiedVault(_ version: String) throws -> URL {
        let destination = temporaryDirectory("fixture-vault")
        try FileManager.default.copyItem(at: fixturesDirectory(version).appendingPathComponent("vault"), to: destination)
        return destination
    }

    @Test(arguments: versions)
    func openFixtureVaultWithPassphrase(version: String) throws {
        let fixture = try Self.manifest(version)
        let vault = try Vault.open(in: try Self.copiedVault(version), passphrase: fixture.passphrase,
                                   deviceSecret: SecretBytes(copying: hex(fixture.deviceSecretHex)), deviceID: fixture.deviceID)
        defer { vault.close() }
        #expect(vault.vaultID == fixture.vaultID)
        let items = try vault.allItems()
        #expect(Set(items.compactMap(\.note?.text)) == Set(fixture.currentNotes + [fixture.draftText]))
        #expect(Set(items.compactMap(\.topic?.name)) == Set(fixture.folders))
        #expect(items.contains { $0.hasUncommittedDraft && $0.note?.text == fixture.draftText })
    }

    @Test(arguments: versions)
    func openFixtureVaultWithRecoveryPhrase(version: String) throws {
        let fixture = try Self.manifest(version)
        let vault = try Vault.open(in: try Self.copiedVault(version), unlocking: .recoveryPhrase(try RecoveryPhrase(parsing: fixture.recoveryPhrase)),
                                   deviceID: UUID())
        defer { vault.close() }
        #expect(try vault.allItems().count == fixture.currentNotes.count + fixture.folders.count + 1)
    }

    @Test(arguments: versions)
    func readFixtureBackupFolder(version: String) throws {
        let fixture = try Self.manifest(version)
        let backup = try BackupReader(directory: Self.fixturesDirectory(version).appendingPathComponent("backup"))
            .unlock(try RecoveryPhrase(parsing: fixture.recoveryPhrase))
        #expect(backup.verify().allHealthy)
        for (generation, notes) in fixture.backupGenerations {
            let items = try backup.contents(generation: UInt64(generation)!).currentItems()
            #expect(Set(items.compactMap(\.note?.text)) == Set(notes), "generation \(generation)")
        }
    }

    @Test(arguments: versions)
    func readFixtureArchive(version: String) throws {
        let fixture = try Self.manifest(version)
        let data = try Data(contentsOf: Self.fixturesDirectory(version).appendingPathComponent("archive.darkoarchive"))
        let backup = try BackupReader(archive: data).unlock(try RecoveryPhrase(parsing: fixture.recoveryPhrase))
        #expect(backup.verify().allHealthy)
        #expect(Set(try backup.contents().currentItems().compactMap(\.note?.text)) == Set(fixture.archiveNotes))
    }

    /// v2 added topics (nesting, templates), fields and sub-notes.
    @Test func v2TopicsFieldsAndSubNotes() throws {
        let fixture = try Self.manifest("v2")
        let vault = try Vault.open(in: try Self.copiedVault("v2"), passphrase: fixture.passphrase,
                                   deviceSecret: SecretBytes(copying: hex(fixture.deviceSecretHex)), deviceID: fixture.deviceID)
        defer { vault.close() }
        let items = try vault.allItems()
        let parentTopic = try #require(items.first { $0.topic?.name == "Fixture Folder" })
        let subTopic = try #require(items.first { $0.topic?.name == "Sub Topic" })
        #expect(subTopic.topic?.parentID == parentTopic.id)
        #expect(subTopic.topic?.template?.entryLabel == "Items")
        #expect(subTopic.topic?.template?.noteFields.map(\.type) == [.rating])
        let rated = try #require(items.first { $0.note?.title == "Rated note" })
        #expect(rated.note?.topicIDs == [subTopic.id, parentTopic.id])
        #expect(rated.note?.properties.first?.data == .rating(4))
        let child = try #require(items.first { $0.note?.title == "Child item" })
        #expect(child.note?.parentID == rated.id)
        #expect(child.note?.topicIDs == [])
        #expect(child.note?.properties.map(\.data) == [.number("12.50"), .date("2024-11-28"), .bool(true), .select("Spicy"), .text("Ask for extra")])
    }

    /// v3 added attachments (schema 2, payload v3, manifest v2, archive v2).
    @Test func v3Attachments() throws {
        let fixture = try Self.manifest("v3")
        let expected = try #require(fixture.attachments)
        let phrase = try RecoveryPhrase(parsing: fixture.recoveryPhrase)
        func check(_ attachments: [NoteAttachment], decrypt: (NoteAttachment) throws -> Data) throws {
            #expect(Set(attachments.map(\.name)) == Set(expected.keys))
            for attachment in attachments {
                #expect(Sodium.blake2b256(try decrypt(attachment)).hexString == expected[attachment.name])
            }
        }

        let directory = try Self.copiedVault("v3")
        let vault = try Vault.open(in: directory, passphrase: fixture.passphrase,
                                   deviceSecret: SecretBytes(copying: hex(fixture.deviceSecretHex)), deviceID: fixture.deviceID)
        defer { vault.close() }
        let note = try #require(try vault.allItems().first { $0.note?.title == "Attached note" }?.note)
        try check(note.attachments) { try BlobFiles.read($0.id, key: SecretBytes(copying: $0.key), in: directory) }
        #expect(note.attachments.first { $0.name == "dots.png" }?.thumbnail != nil)

        for backup in [try BackupReader(directory: Self.fixturesDirectory("v3").appendingPathComponent("backup")).unlock(phrase),
                       try BackupReader(url: Self.fixturesDirectory("v3").appendingPathComponent("archive.darkoarchive")).unlock(phrase)] {
            let contents = try backup.contents()
            let backedUp = try #require(try contents.currentItems().first { $0.note?.title == "Attached note" }?.note)
            try check(backedUp.attachments) { attachment in
                var out = Data()
                try contents.decryptAttachment(id: attachment.id, key: attachment.key) { out.append($0) }
                return out
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DARKO_WRITE_FIXTURES"] != nil))
    func generateFixtures() throws {
        let version = try #require(ProcessInfo.processInfo.environment["DARKO_WRITE_FIXTURES"])
        try #require(version.range(of: "^v[0-9]+$", options: .regularExpression) != nil, "use a name like v2")
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(version)")
        // Committed fixtures are never regenerated.
        try #require(!FileManager.default.fileExists(atPath: output.path), "\(output.path) already exists")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let passphrase = "Fixture passphrase, caf\u{00e9} \u{2713}"
        let deviceSecret = SecretBytes(copying: bytes(0x20 ... 0x3f))
        let deviceID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let recovery = RecoveryPhrase.generate()
        // Real Argon2id, but at 8 MiB so the suite stays fast.
        let kdf = KDFParams(unchecked: 3, memLimitBytes: 8 << 20, salt: Sodium.randomData(count: KDFParams.saltBytes))
        let key = try PassphraseKey.derive(passphrase: passphrase, deviceSecret: deviceSecret, kdf: kdf, vaultID: UUID())
        let vault = try Vault.create(in: output.appendingPathComponent("vault"), passphraseKey: key, recoveryPhrase: recovery, deviceID: deviceID)

        let folder = try vault.create(topic("Fixture Folder", at: 1_733_000_000_000), commit: true)
        let first = try vault.create(note("Groceries\nmilk\neggs", topic: folder.id), commit: true)
        _ = try vault.create(note("\u{00dc}n\u{00ef}c\u{00f6}d\u{00e9} \u{1f510} \u{65e5}\u{672c}\u{8a9e}"), commit: true)
        let doomed = try vault.create(note("This note gets deleted"), commit: true)
        _ = try BackupWriter.write(try vault.backupSnapshot(), toDirectory: output.appendingPathComponent("backup"), nowMs: 1_733_000_000_000)
        let generation1 = ["Groceries\nmilk\neggs", "\u{00dc}n\u{00ef}c\u{00f6}d\u{00e9} \u{1f510} \u{65e5}\u{672c}\u{8a9e}", "This note gets deleted"]

        try vault.saveDraft(first.id, note("Groceries\nmilk\neggs\nbread", topic: folder.id))
        try vault.commitDraft(first.id)
        try vault.delete(doomed.id)
        _ = try BackupWriter.write(try vault.backupSnapshot(), toDirectory: output.appendingPathComponent("backup"), nowMs: 1_733_000_100_000)
        let current = ["Groceries\nmilk\neggs\nbread", "\u{00dc}n\u{00ef}c\u{00f6}d\u{00e9} \u{1f510} \u{65e5}\u{672c}\u{8a9e}"]

        let archive = try BackupWriter.archive(try vault.backupSnapshot(), nowMs: 1_733_000_200_000)
        try archive.write(to: output.appendingPathComponent("archive.darkoarchive"))

        // v2 content: a nested topic with a template, a note with a field, and a sub-note.
        let ratingField = PropertyDefinition(name: "Rating", type: .rating)
        let priceField = PropertyDefinition(name: "Price", type: .number)
        let template = TopicTemplate(noteFields: [ratingField], entryLabel: "Items", entryFields: [priceField])
        let subTopic = try vault.create(topic("Sub Topic", parent: folder.id, template: template, at: 1_733_000_300_000), commit: true)
        let rated = try vault.create(.note(NoteContent(
            text: "Rated note\nwith a field", topicIDs: [subTopic.id, folder.id],
            properties: [PropertyValue(id: ratingField.id, name: "Rating", data: .rating(4))],
            createdMs: 1_733_000_300_000, modifiedMs: 1_733_000_300_000)), commit: true)
        _ = try vault.create(.note(NoteContent(
            text: "Child item\nnotes", parentID: rated.id,
            properties: [PropertyValue(id: priceField.id, name: "Price", data: .number("12.50")),
                         PropertyValue(id: UUID(), name: "Visited", data: .date("2024-11-28")),
                         PropertyValue(id: UUID(), name: "Again", data: .bool(true)),
                         PropertyValue(id: UUID(), name: "Style", data: .select("Spicy")),
                         PropertyValue(id: UUID(), name: "Tip", data: .text("Ask for extra"))],
            createdMs: 1_733_000_300_000, modifiedMs: 1_733_000_300_000)), commit: true)
        // v3 content: a note with two attachments, one with a thumbnail.
        let attachedText = "Attached note\nwith files"
        var attachedContent = NoteContent(text: attachedText, topicIDs: [folder.id], createdMs: 1_733_000_350_000, modifiedMs: 1_733_000_350_000)
        var attachmentHashes = [String: String]()
        var newBlobs = [BlobRecord]()
        for (name, type, data, thumbnail) in [
            ("hello.txt", "public.plain-text", Data("Hello from an attachment \u{1f4ce}\n".utf8), nil as Data?),
            ("dots.png", "public.png", try fixturePNG(), try fixturePNG(size: 4)),
        ] {
            let key = SecretBytes(randomCount: 32)
            let record = try BlobFiles.write(data, key: key, in: vault.directory)
            newBlobs.append(record)
            var thumb: NoteAttachment.Thumbnail?
            if let thumbnail {
                let thumbKey = SecretBytes(randomCount: 32)
                let thumbRecord = try BlobFiles.write(thumbnail, key: thumbKey, in: vault.directory)
                newBlobs.append(thumbRecord)
                thumb = .init(id: thumbRecord.id, key: thumbKey.withUnsafeBytes { Data($0) })
            }
            attachedContent.attachments.append(NoteAttachment(
                id: record.id, name: name, type: type, size: Int64(data.count), key: key.withUnsafeBytes { Data($0) },
                createdMs: 1_733_000_350_000, thumbnail: thumb))
            attachmentHashes[name] = Sodium.blake2b256(data).hexString
        }
        let attached = try vault.create(.note(NoteContent(text: attachedText, createdMs: 1_733_000_350_000, modifiedMs: 1_733_000_350_000)), commit: true)
        try vault.update(attached.id, .note(attachedContent), adding: newBlobs)
        let currentWithV2 = current + ["Rated note\nwith a field", "Child item\nnotes", attachedText]
        let generation3 = currentWithV2
        _ = try BackupWriter.write(try vault.backupSnapshot(), toDirectory: output.appendingPathComponent("backup"), nowMs: 1_733_000_400_000)
        try BackupWriter.archive(try vault.backupSnapshot(), nowMs: 1_733_000_500_000)
            .write(to: output.appendingPathComponent("archive.darkoarchive"))

        let draftText = "Unsaved thought"
        _ = try vault.create(note(draftText), commit: false)
        let vaultID = vault.vaultID
        vault.close()

        let manifest = FixtureManifest(
            passphrase: passphrase, deviceSecretHex: deviceSecret.hexString, deviceID: deviceID,
            recoveryPhrase: recovery.phrase, vaultID: vaultID, currentNotes: currentWithV2, folders: ["Fixture Folder", "Sub Topic"],
            draftText: draftText, backupGenerations: ["1": generation1, "2": current, "3": generation3], archiveNotes: currentWithV2,
            attachments: attachmentHashes
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(manifest).write(to: output.appendingPathComponent("fixture.json"))
    }
}

/// A tiny PNG of colored squares, for fixtures.
func fixturePNG(size: Int = 8) throws -> Data {
    let context = try #require(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: size / 2, height: size / 2))
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: size / 2, y: size / 2, width: size / 2, height: size / 2))
    let image = try #require(context.makeImage())
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
    return output as Data
}
