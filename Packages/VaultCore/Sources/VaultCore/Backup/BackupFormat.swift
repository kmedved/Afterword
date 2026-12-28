// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Plaintext header of a backup folder or archive. Contains nothing secret:
/// the master key is wrapped by the Recovery Key, which is 256 random bits.
public struct BackupHeader: Codable, Equatable, Sendable {
    public static let formatName = "darko-backup"
    public static let currentVersion = 1

    public let format: String
    public let version: Int
    public let vaultID: UUID
    public let recoveryKeyIDHex: String
    public let recoveryWrappedVMK: Data

    public var recoveryKeyID: Data { Data(hexString: recoveryKeyIDHex) ?? Data() }
    public var formattedRecoveryKeyID: String { formatRecoveryKeyID(recoveryKeyID) }

    init(vaultID: UUID, recoveryKeyID: Data, recoveryWrappedVMK: Data) {
        self.format = Self.formatName
        self.version = Self.currentVersion
        self.vaultID = vaultID
        self.recoveryKeyIDHex = recoveryKeyID.hexString
        self.recoveryWrappedVMK = recoveryWrappedVMK
    }

    enum CodingKeys: String, CodingKey {
        case format, version, vaultID = "vault_id", recoveryKeyIDHex = "recovery_key_id", recoveryWrappedVMK = "recovery_wrapped_vmk"
    }

    func validate() throws(VaultError) {
        guard format == Self.formatName else { throw .unsupportedFormat("not a Darko Notes backup") }
        guard version == Self.currentVersion else { throw .unsupportedFormat("backup version \(version)") }
        guard recoveryKeyID.count == 8 else { throw .corrupted("backup header recovery key ID") }
    }

    func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data()
    }

    static func decode(_ data: Data) throws(VaultError) -> BackupHeader {
        let header: BackupHeader
        do { header = try JSONDecoder().decode(BackupHeader.self, from: data) } catch {
            throw .unsupportedFormat("backup header: \(error)")
        }
        try header.validate()
        return header
    }
}

/// Decrypted manifest: which records make up one backup generation.
struct BackupManifest: Codable, Equatable, Sendable {
    /// 2 since M3: `blobs`, and `blob_ids` on revision entries.
    static let currentVersion = 2

    struct RevisionEntry: Codable, Hashable, Sendable {
        let revisionID: UUID
        let objectID: UUID
        /// BLAKE2b-256 of the sealed object file, hex.
        let objectHash: String
        /// NoteAttachment files the revision uses (v2; omitted when none), so a
        /// restore can record them without decrypting anything.
        var blobIDs: [UUID]?

        enum CodingKeys: String, CodingKey {
            case revisionID = "revision_id", objectID = "object_id", objectHash = "object_hash", blobIDs = "blob_ids"
        }
    }

    /// An attachment file, stored verbatim in `blobs/` (v2).
    struct BlobEntry: Codable, Hashable, Sendable {
        let blobID: UUID
        /// BLAKE2b-256 of the encrypted file, hex.
        let hash: String
        /// Size of the encrypted file in bytes.
        let size: Int64

        init(_ record: BlobRecord) {
            blobID = record.id
            hash = record.hash.hexString
            size = record.byteCount
        }

        var record: BlobRecord? {
            guard let digest = Data(hexString: hash), digest.count == 32, size >= 0 else { return nil }
            return BlobRecord(id: blobID, byteCount: size, hash: digest)
        }

        enum CodingKeys: String, CodingKey { case blobID = "blob_id", hash, size }
    }

    let version: Int
    let generation: UInt64
    let createdMs: UInt64
    let deviceID: UUID
    let spaceKeys: [SpaceKeyRecord]
    let items: [ItemRecord]
    let revisions: [RevisionEntry]
    /// Missing in v1 manifests.
    var blobs: [BlobEntry]?

    enum CodingKeys: String, CodingKey {
        case version = "v", generation, createdMs = "created_ms", deviceID = "device_id"
        case spaceKeys = "space_keys", items, revisions, blobs
    }

    /// The attachment files, checked; a malformed entry fails the manifest.
    func blobRecords() throws(VaultError) -> [BlobRecord] {
        var records = [BlobRecord]()
        var seen = Set<UUID>()
        for entry in blobs ?? [] {
            guard let record = entry.record, seen.insert(record.id).inserted else { throw .corrupted("manifest attachment entry") }
            records.append(record)
        }
        return records
    }

    func sealed(backupKey: SecretBytes, vaultID: UUID) throws(VaultError) -> Data {
        var framed = Padding.frame(try encodeJSON(self))
        defer { framed.wipe() }
        return Envelope.seal(framed, key: backupKey, label: .backupManifest, fields: [vaultID.data, .bigEndian(generation)])
    }

    static func open(_ sealed: Data, backupKey: SecretBytes, vaultID: UUID, generation: UInt64) throws(VaultError) -> BackupManifest {
        let framed = try Envelope.openData(sealed, key: backupKey, label: .backupManifest, fields: [vaultID.data, .bigEndian(generation)])
        let manifest: BackupManifest = try decodeJSON(try Padding.unframe(framed))
        guard manifest.version <= currentVersion else { throw .unsupportedFormat("manifest version \(manifest.version)") }
        guard manifest.generation == generation else { throw .corrupted("manifest generation mismatch") }
        return manifest
    }
}

/// One revision record as stored in a backup object.
struct BackupObject: Codable, Equatable, Sendable {
    static let currentVersion = 1
    let version: Int
    let revision: RevisionRecord

    enum CodingKeys: String, CodingKey { case version = "v", revision }

    static func seal(_ revision: RevisionRecord, objectID: UUID, backupKey: SecretBytes, vaultID: UUID) throws(VaultError) -> Data {
        var committed = revision
        committed.committed = true
        var framed = Padding.frame(try encodeJSON(BackupObject(version: currentVersion, revision: committed)))
        defer { framed.wipe() }
        return Envelope.seal(framed, key: backupKey, label: .backupObject, fields: [vaultID.data, objectID.data])
    }

    static func open(_ sealed: Data, objectID: UUID, backupKey: SecretBytes, vaultID: UUID) throws(VaultError) -> RevisionRecord {
        let framed = try Envelope.openData(sealed, key: backupKey, label: .backupObject, fields: [vaultID.data, objectID.data])
        let object: BackupObject = try decodeJSON(try Padding.unframe(framed))
        guard object.version <= currentVersion else { throw .unsupportedFormat("backup object version \(object.version)") }
        return object.revision
    }
}

/// Ciphertext and keys captured from an unlocked vault for a backup run.
public struct BackupSnapshot: Sendable {
    let vaultID: UUID
    let deviceID: UUID
    let recoveryKeyID: Data
    let recoveryWrappedVMK: Data
    let backupKey: SecretBytes
    let spaceKeys: [SpaceKeyRecord]
    let items: [ItemRecord]
    let revisions: [RevisionRecord]
    /// NoteAttachment files the revisions use, and which revision uses which.
    let blobs: [BlobRecord]
    let revisionBlobs: [UUID: [UUID]]
    /// Where the vault keeps them, to copy from.
    let blobsDirectory: URL

    public var itemCount: Int { items.filter { !$0.deleted }.count }
    /// Every attachment file the backup will hold.
    public var blobIDs: Set<UUID> { Set(blobs.map(\.id)) }

    var header: BackupHeader {
        BackupHeader(vaultID: vaultID, recoveryKeyID: recoveryKeyID, recoveryWrappedVMK: recoveryWrappedVMK)
    }
}

/// A fully decrypted-key view of one backup generation, ready to restore.
public struct BackupContents: Sendable {
    public let header: BackupHeader
    public let generation: UInt64
    public let createdMs: UInt64
    let masterKey: SecretBytes
    let spaceKeys: [SpaceKeyRecord]
    let items: [ItemRecord]
    let revisions: [RevisionRecord]
    let blobs: [BlobRecord]
    let revisionBlobs: [UUID: [UUID]]
    let store: any BackupStore

    /// Copies every attachment file into a vault folder's `blobs/`,
    /// streaming each one and checking its size and hash. The app runs this
    /// off the main actor, then calls `Vault.restore(…, attachmentsCopied: true)`.
    public func copyAttachments(into vaultDirectory: URL) throws {
        try copyBlobs(into: vaultDirectory)
    }

    func copyBlobs(into vaultDirectory: URL) throws {
        guard !blobs.isEmpty else { return }
        try BlobFiles.prepareDirectory(in: vaultDirectory)
        for blob in blobs {
            let source = try store.openBlob(blob.id)
            defer { source.close() }
            try BlobFiles.copyVerified(blob, to: BlobFiles.url(blob.id, in: vaultDirectory), protected: true) { write in
                while true {
                    let piece = try source.read(1 << 20)
                    if piece.isEmpty { break }
                    try write(piece)
                }
            }
        }
    }

    /// Decrypts one attachment from the backup, piece by piece (for
    /// `darko-recover export`).
    public func decryptAttachment(id: UUID, key: Data, write: (Data) throws -> Void) throws {
        guard blobs.contains(where: { $0.id == id }) else { throw VaultError.notFound("attachment \(id) in this backup") }
        let source = try store.openBlob(id)
        defer { source.close() }
        let secret = SecretBytes(copying: key)
        try BlobCipher.decrypt(key: secret, blobID: id, read: { try source.read($0) }, write: write)
    }

    /// Decrypts the head of every item that isn't deleted.
    public func currentItems() throws(VaultError) -> [Item] {
        var keys = [String: SecretBytes]()
        for record in spaceKeys {
            keys["\(record.spaceID)/\(record.keyEpoch)"] = try RecordCrypto.unwrapSpaceKey(record, masterKey: masterKey, vaultID: header.vaultID)
        }
        let revisionsByID = Dictionary(revisions.map { ($0.revisionID, $0) }, uniquingKeysWith: { first, _ in first })
        var result = [Item]()
        for item in items where !item.deleted {
            guard let head = item.headRevisionID, let revision = revisionsByID[head] else {
                throw .corrupted("backup is missing the current revision of an item")
            }
            guard let key = keys["\(item.spaceID)/\(revision.keyEpoch)"] else { throw .corrupted("backup is missing a space key") }
            let content = try RecordCrypto.openRevision(revision, itemID: item.itemID, revisionID: head, type: item.itemType,
                                                        spaceID: item.spaceID, spaceKey: key)
            result.append(Item(id: item.itemID, type: item.itemType, content: content, currentRevisionID: head, hasUncommittedDraft: false))
        }
        return result
    }
}

func encodeJSON<T: Encodable>(_ value: T) throws(VaultError) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    do { return try encoder.encode(value) } catch { throw .invalidArgument("encode: \(error)") }
}

func decodeJSON<T: Decodable>(_ data: Data) throws(VaultError) -> T {
    do { return try JSONDecoder().decode(T.self, from: data) } catch { throw .corrupted("decode: \(error)") }
}
