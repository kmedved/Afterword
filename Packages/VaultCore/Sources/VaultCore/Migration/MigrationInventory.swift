// SPDX-License-Identifier: GPL-3.0-or-later

import CryptoKit
import Foundation

/// Everything a DARKO Notes archive or a vault holds, listed so the two can be
/// compared: each item (live and deleted), every saved revision with a hash of
/// its decrypted content, and every encrypted attachment file.
///
/// It is computed the same way from an archive (`BackupContents`) and from a
/// restored vault that was closed and reopened (`Vault`), each from its own
/// records and files. Nothing may be pruned, expired or cleaned up in a restored
/// vault until the two match (`OpenVault.restore`).
public struct MigrationInventory: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case note, subNote = "sub_note", topic
    }

    public struct ItemEntry: Codable, Equatable, Sendable {
        public let id: UUID
        public let spaceID: UUID
        /// Taken from the item's current revision: a sub-note is a note with a parent.
        public let kind: Kind
        public let deleted: Bool
        public let updatedHLC: UInt64
        public let headRevisionID: UUID
    }

    public struct RevisionEntry: Codable, Equatable, Sendable {
        public let id: UUID
        public let itemID: UUID
        /// May name a revision that retention removed long ago.
        public let parentID: UUID?
        public let deviceID: UUID
        public let hlc: UInt64
        /// SHA-256 of the decrypted content in canonical JSON (sorted keys).
        public let contentSHA256: String
        /// SHA-256 of the encrypted record as stored, so even a field this version doesn't know is covered.
        public let sealedSHA256: String
        public let blobIDs: [UUID]
    }

    /// An encrypted attachment or thumbnail file that decrypts in full.
    public struct BlobEntry: Codable, Equatable, Sendable {
        public let id: UUID
        public let byteCount: Int64
        public let blake2b: String
        public let sha256: String
        public let decryptedByteCount: Int64
    }

    public let vaultID: UUID
    public let recoveryKeyID: String
    /// The master key as wrapped by the Recovery Key: the 24 words must keep opening the restored vault.
    public let recoveryWrapSHA256: String
    /// Each list is sorted by ID.
    public let items: [ItemEntry]
    public let revisions: [RevisionEntry]
    public let blobs: [BlobEntry]
    /// What is missing, unreadable or doesn't belong to anything. Must be empty.
    public let failures: [String]

    public func count(_ kind: Kind, deleted: Bool = false) -> Int {
        items.count { $0.kind == kind && $0.deleted == deleted }
    }

    public var liveItemCount: Int { items.count { !$0.deleted } }
    public var deletedItemCount: Int { items.count { $0.deleted } }

    /// SHA-256 of the whole inventory.
    var digest: Data {
        Data(SHA256.hash(data: (try? encodeJSON(self)) ?? Data()))
    }

    /// What differs in `other`, for people to read. Empty when both list exactly the same things.
    public func differences(from other: MigrationInventory) -> [String] {
        var found = [String]()
        if vaultID != other.vaultID { found.append("different vault") }
        if recoveryKeyID != other.recoveryKeyID || recoveryWrapSHA256 != other.recoveryWrapSHA256 {
            found.append("different Recovery Key")
        }
        func compare<Entry: Equatable>(_ name: String, _ mine: [Entry], _ theirs: [Entry], id: (Entry) -> UUID) {
            let left = Dictionary(mine.map { (id($0), $0) }, uniquingKeysWith: { first, _ in first })
            let right = Dictionary(theirs.map { (id($0), $0) }, uniquingKeysWith: { first, _ in first })
            let missing = left.keys.count { right[$0] == nil }
            let extra = right.keys.count { left[$0] == nil }
            let changed = left.count { key, entry in right[key].map { $0 != entry } ?? false }
            if missing > 0 { found.append("\(missing) \(name) missing") }
            if extra > 0 { found.append("\(extra) unexpected \(name)") }
            if changed > 0 { found.append("\(changed) \(name) changed") }
        }
        compare("items", items, other.items, id: \.id)
        compare("versions", revisions, other.revisions, id: \.id)
        compare("attachment files", blobs, other.blobs, id: \.id)
        found += failures + other.failures
        // Catches anything the lists above don't, such as an entry listed twice.
        if found.isEmpty, self != other { found.append("the lists don't match") }
        return found
    }
}

/// Reads an encrypted attachment file in pieces: up to `count` bytes, empty at the end.
typealias BlobRead = (_ count: Int) throws -> Data

extension MigrationInventory {
    /// - Parameter withBlob: opens an encrypted attachment file and passes a reader for it to the closure.
    init(
        header: (vaultID: UUID, recoveryKeyID: Data, recoveryWrappedVMK: Data),
        masterKey: SecretBytes,
        spaceKeys: [SpaceKeyRecord],
        items: [ItemRecord],
        revisions: [RevisionRecord],
        blobs: [BlobRecord],
        revisionBlobs: [UUID: [UUID]],
        withBlob: (UUID, (BlobRead) throws -> Void) throws -> Void
    ) {
        var failures = [String]()
        var keys = [String: SecretBytes]()
        for record in spaceKeys {
            do {
                keys["\(record.spaceID)/\(record.keyEpoch)"] = try RecordCrypto.unwrapSpaceKey(record, masterKey: masterKey, vaultID: header.vaultID)
            } catch {
                failures.append("space key \(record.spaceID): \(error.description)")
            }
        }

        let itemsByID = Dictionary(items.map { ($0.itemID, $0) }, uniquingKeysWith: { first, _ in first })
        if itemsByID.count != items.count { failures.append("an item is listed twice") }

        // Every revision, not only the current ones.
        var contents = [UUID: ItemContent]()
        var blobKeys = [UUID: Data]()
        var revisionEntries = [RevisionEntry]()
        for revision in revisions {
            let name = "version \(revision.revisionID)"
            guard contents[revision.revisionID] == nil else { failures.append("\(name) is listed twice"); continue }
            guard revision.committed else { failures.append("\(name) is an unsaved draft"); continue }
            guard let item = itemsByID[revision.itemID] else { failures.append("\(name) belongs to no item"); continue }
            guard let key = keys["\(item.spaceID)/\(revision.keyEpoch)"] else { failures.append("\(name) has no space key"); continue }
            do {
                let content = try RecordCrypto.openRevision(revision, itemID: item.itemID, revisionID: revision.revisionID,
                                                            type: item.itemType, spaceID: item.spaceID, spaceKey: key)
                contents[revision.revisionID] = content
                let listed = Set(revisionBlobs[revision.revisionID] ?? [])
                if case .note(let note) = content {
                    if Set(note.blobIDs) != listed { failures.append("\(name) and its list of attachments don't agree") }
                    for attachment in note.attachments {
                        for (id, key) in [(attachment.id, attachment.key)] + (attachment.thumbnail.map { [($0.id, $0.key)] } ?? []) {
                            if blobKeys.updateValue(key, forKey: id).map({ $0 != key }) ?? false {
                                failures.append("attachment \(id) has two keys")
                            }
                        }
                    }
                }
                var json = try content.encodedJSON()
                defer { json.wipe() }
                revisionEntries.append(RevisionEntry(
                    id: revision.revisionID, itemID: revision.itemID, parentID: revision.parentRevisionID,
                    deviceID: revision.deviceID, hlc: revision.hlc,
                    contentSHA256: Data(SHA256.hash(data: json)).hexString,
                    sealedSHA256: Data(SHA256.hash(data: revision.wrappedDEK + revision.content)).hexString,
                    blobIDs: listed.sorted { $0.uuidString < $1.uuidString }
                ))
            } catch {
                failures.append("\(name): \(error.description)")
            }
        }

        var itemEntries = [ItemEntry]()
        for item in itemsByID.values {
            guard let head = item.headRevisionID, let content = contents[head],
                  revisions.contains(where: { $0.revisionID == head && $0.itemID == item.itemID }) else {
                failures.append("item \(item.itemID) has no readable current version")
                continue
            }
            let kind: Kind = switch content {
            case .topic: .topic
            case .note(let note): note.parentID == nil ? .note : .subNote
            }
            itemEntries.append(ItemEntry(id: item.itemID, spaceID: item.spaceID, kind: kind, deleted: item.deleted,
                                         updatedHLC: item.updatedHLC, headRevisionID: head))
        }

        // Every attachment file: its size, its recorded hash, and a full authenticated decryption.
        var blobEntries = [BlobEntry]()
        for blob in blobs {
            guard let key = blobKeys.removeValue(forKey: blob.id) else {
                failures.append("attachment \(blob.id) belongs to no version")
                continue
            }
            do {
                try withBlob(blob.id) { read in
                    let blake = Blake2bHasher()
                    var sha = SHA256()
                    var byteCount: Int64 = 0
                    var decrypted: Int64 = 0
                    func hashed(_ count: Int) throws -> Data {
                        let piece = try read(count)
                        blake.update(piece)
                        sha.update(data: piece)
                        byteCount += Int64(piece.count)
                        return piece
                    }
                    try BlobCipher.decrypt(key: SecretBytes(copying: key), blobID: blob.id, read: hashed) { decrypted += Int64($0.count) }
                    while try !hashed(1 << 20).isEmpty {}
                    let hash = blake.finish()
                    guard byteCount == blob.byteCount, hash == blob.hash else { throw VaultError.corrupted("it doesn't match its hash") }
                    blobEntries.append(BlobEntry(id: blob.id, byteCount: byteCount, blake2b: hash.hexString,
                                                 sha256: Data(sha.finalize()).hexString, decryptedByteCount: decrypted))
                }
            } catch {
                failures.append("attachment \(blob.id): \((error as? VaultError)?.description ?? error.localizedDescription)")
            }
        }
        for id in blobKeys.keys { failures.append("attachment \(id) is missing") }

        vaultID = header.vaultID
        recoveryKeyID = header.recoveryKeyID.hexString
        recoveryWrapSHA256 = Data(SHA256.hash(data: header.recoveryWrappedVMK)).hexString
        self.items = itemEntries.sorted { $0.id.uuidString < $1.id.uuidString }
        self.revisions = revisionEntries.sorted { $0.id.uuidString < $1.id.uuidString }
        self.blobs = blobEntries.sorted { $0.id.uuidString < $1.id.uuidString }
        self.failures = failures.sorted()
    }
}

extension BackupContents {
    /// Lists this backup generation, reading every attachment file. Slow for large archives: call it off the main actor.
    public func migrationInventory() -> MigrationInventory {
        MigrationInventory(
            header: (header.vaultID, header.recoveryKeyID, header.recoveryWrappedVMK), masterKey: masterKey,
            spaceKeys: spaceKeys, items: items, revisions: revisions, blobs: blobs, revisionBlobs: revisionBlobs
        ) { id, body in
            let source = try store.openBlob(id)
            defer { source.close() }
            try body { try source.read($0) }
        }
    }
}

/// What was checked when an archive was verified or restored, kept as JSON beside the vault.
public struct MigrationReceipt: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let archiveSHA256: String
    public let archiveByteCount: Int64
    public let archiveCreatedMs: UInt64
    public let verifiedMs: UInt64
    public let inventory: MigrationInventory

    init(archive: ArchiveFingerprint, createdMs: UInt64, inventory: MigrationInventory, nowMs: UInt64) {
        version = Self.currentVersion
        archiveSHA256 = archive.sha256
        archiveByteCount = archive.byteCount
        archiveCreatedMs = createdMs
        verifiedMs = nowMs
        self.inventory = inventory
    }

    /// A short code over the archive file and everything in it. The Mac and the iPhone show the same one
    /// when they checked the same archive and found the same things.
    public var code: String {
        formatRecoveryKeyID(Data(SHA256.hash(data: Data(archiveSHA256.utf8) + inventory.digest)).prefix(8))
    }

    public func encoded() throws(VaultError) -> Data { try encodeJSON(self) }

    public static func decode(_ data: Data) throws(VaultError) -> MigrationReceipt {
        let receipt: MigrationReceipt = try decodeJSON(data)
        guard receipt.version <= currentVersion else { throw .unsupportedFormat("migration receipt version \(receipt.version)") }
        return receipt
    }
}

/// The archive file itself, exactly as exported.
public struct ArchiveFingerprint: Equatable, Sendable {
    public let sha256: String
    public let byteCount: Int64

    public init(contentsOf url: URL) throws {
        var hasher = SHA256()
        var count: Int64 = 0
        try BlobFiles.stream(url) { piece in
            hasher.update(data: piece)
            count += Int64(piece.count)
        }
        sha256 = Data(hasher.finalize()).hexString
        byteCount = count
    }
}
