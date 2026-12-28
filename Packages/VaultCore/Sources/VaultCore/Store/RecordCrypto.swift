// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Encrypted records as stored in the database and in backups. Everything
/// here is either ciphertext or metadata that is needed before decryption.
struct SpaceKeyRecord: Equatable, Sendable, Codable {
    let spaceID: UUID
    let keyEpoch: UInt32
    let wrappedKey: Data

    enum CodingKeys: String, CodingKey { case spaceID = "space_id", keyEpoch = "key_epoch", wrappedKey = "wrapped_key" }
}

struct ItemRecord: Equatable, Sendable, Codable {
    let itemID: UUID
    let spaceID: UUID
    let itemType: ItemType
    var headRevisionID: UUID?
    var draftRevisionID: UUID?
    var deleted: Bool
    var updatedHLC: UInt64

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id", spaceID = "space_id", itemType = "item_type", headRevisionID = "head_revision_id"
        case draftRevisionID = "draft_revision_id", deleted, updatedHLC = "updated_hlc"
    }
}

struct RevisionRecord: Equatable, Sendable, Codable {
    let revisionID: UUID
    let itemID: UUID
    let parentRevisionID: UUID?
    let deviceID: UUID
    let hlc: UInt64
    var committed: Bool
    let keyEpoch: UInt32
    let wrappedDEK: Data
    let content: Data

    enum CodingKeys: String, CodingKey {
        case revisionID = "revision_id", itemID = "item_id", parentRevisionID = "parent_revision_id"
        case deviceID = "device_id", hlc, committed, keyEpoch = "key_epoch", wrappedDEK = "wrapped_dek", content
    }
}

/// The encryption steps for the key hierarchy below the master key.
enum RecordCrypto {
    static func wrapSpaceKey(_ spaceKey: SecretBytes, masterKey: SecretBytes, vaultID: UUID, spaceID: UUID, epoch: UInt32) -> Data {
        Envelope.seal(spaceKey, key: masterKey, label: .spaceKey, fields: [vaultID.data, spaceID.data, .bigEndian(epoch)])
    }

    static func unwrapSpaceKey(_ record: SpaceKeyRecord, masterKey: SecretBytes, vaultID: UUID) throws(VaultError) -> SecretBytes {
        try Envelope.open(record.wrappedKey, key: masterKey, label: .spaceKey,
                          fields: [vaultID.data, record.spaceID.data, .bigEndian(record.keyEpoch)])
    }

    /// Encrypts one revision under a fresh DEK, wrapped by the Space key.
    static func sealRevision(
        _ content: ItemContent,
        itemID: UUID,
        revisionID: UUID,
        spaceID: UUID,
        epoch: UInt32,
        spaceKey: SecretBytes
    ) throws(VaultError) -> (wrappedDEK: Data, content: Data) {
        let dek = SecretBytes(randomCount: 32)
        let wrappedDEK = Envelope.seal(dek, key: spaceKey, label: .dek,
                                       fields: [spaceID.data, .bigEndian(epoch), itemID.data, revisionID.data])
        var framed = Padding.frame(try content.encodedJSON())
        defer { framed.wipe() }
        let sealed = Envelope.seal(framed, key: dek, label: .item,
                                   fields: [itemID.data, revisionID.data, Data([content.type.rawValue])])
        return (wrappedDEK, sealed)
    }

    /// `itemID` is the item that points at this revision (from the items
    /// table or manifest), not the revision row's own `item_id`. Binding the
    /// expected ID means repointing item B's head at item A's revision fails.
    static func openRevision(
        _ revision: RevisionRecord,
        itemID: UUID,
        revisionID: UUID,
        type: ItemType,
        spaceID: UUID,
        spaceKey: SecretBytes
    ) throws(VaultError) -> ItemContent {
        let dek = try Envelope.open(revision.wrappedDEK, key: spaceKey, label: .dek,
                                    fields: [spaceID.data, .bigEndian(revision.keyEpoch), itemID.data, revisionID.data])
        var framed = try Envelope.openData(revision.content, key: dek, label: .item,
                                           fields: [itemID.data, revisionID.data, Data([type.rawValue])])
        defer { framed.wipe() }
        var json = try Padding.unframe(framed)
        defer { json.wipe() }
        return try ItemContent.decode(json, type: type)
    }
}
