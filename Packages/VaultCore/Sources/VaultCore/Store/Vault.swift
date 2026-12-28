// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The parts of the vault header that are readable before unlocking.
public struct VaultHeader: Equatable, Sendable {
    public let vaultID: UUID
    public let kdf: KDFParams
    public let recoveryKeyID: Data
    public let createdMs: Int64
    let passphraseWrappedVMK: Data
    let recoveryWrappedVMK: Data

    public var formattedRecoveryKeyID: String { formatRecoveryKeyID(recoveryKeyID) }
}

/// Key material for a new vault (or a restore), prepared off the main thread
/// because deriving the KEK runs Argon2id.
public struct PassphraseKey: Sendable {
    public let vaultID: UUID
    public let kdf: KDFParams
    public let kek: SecretBytes

    /// Runs Argon2id. Slow by design.
    public static func derive(
        passphrase: String,
        deviceSecret: SecretBytes,
        kdf: KDFParams,
        vaultID: UUID
    ) throws(VaultError) -> PassphraseKey {
        let kek = try KeyDerivation.passphraseKEK(passphrase: passphrase, deviceSecret: deviceSecret, params: kdf, vaultID: vaultID)
        return PassphraseKey(vaultID: vaultID, kdf: kdf, kek: kek)
    }
}

public enum UnlockMethod: Sendable {
    /// A KEK from `PassphraseKey.derive` using the header's vault ID and KDF params.
    case passphraseKey(SecretBytes)
    case recoveryPhrase(RecoveryPhrase)
    /// The master key itself, as stored behind Face ID.
    case masterKey(SecretBytes)
}

/// An unlocked vault. Not thread-safe; use it from one isolation domain
/// (the app keeps it on the main actor).
public final class Vault {
    public static let databaseFileName = "vault.sqlite"
    /// 2 since M3 (attachments). Version 1 vaults are migrated when opened.
    public static let schemaVersion = 2

    public let directory: URL
    public let vaultID: UUID
    public let deviceID: UUID
    public private(set) var header: VaultHeader
    public private(set) var defaultSpaceID: UUID

    private let db: SQLiteDatabase
    private var masterKey: SecretBytes
    private var spaceKeys: [UUID: (epoch: UInt32, key: SecretBytes)]
    private var clock: HybridLogicalClock

    // MARK: Opening

    public static func databaseURL(in directory: URL) -> URL {
        directory.appendingPathComponent(databaseFileName)
    }

    public static func exists(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: databaseURL(in: directory).path)
    }

    /// Reads the header without unlocking. Doesn't migrate anything.
    public static func readHeader(in directory: URL) throws(VaultError) -> VaultHeader {
        let db = try SQLiteDatabase(url: databaseURL(in: directory), create: false)
        defer { db.close() }
        _ = try checkSchema(db)
        return try loadHeader(db)
    }

    public static func open(in directory: URL, unlocking method: UnlockMethod, deviceID: UUID) throws(VaultError) -> Vault {
        let db = try SQLiteDatabase(url: databaseURL(in: directory), create: false)
        do throws(VaultError) {
            let version = try checkSchema(db)
            let header = try loadHeader(db)
            let masterKey: SecretBytes
            switch method {
            case .passphraseKey(let kek):
                masterKey = try Envelope.open(header.passphraseWrappedVMK, key: kek, label: .vmkPassphrase,
                                              fields: [header.vaultID.data, header.kdf.encoded])
            case .recoveryPhrase(let phrase):
                guard KeyDerivation.recoveryKeyID(recoveryKey: phrase.key, vaultID: header.vaultID) == header.recoveryKeyID else {
                    throw VaultError.recoveryKeyMismatch
                }
                let rkek = KeyDerivation.recoveryKEK(recoveryKey: phrase.key, vaultID: header.vaultID)
                masterKey = try Envelope.open(header.recoveryWrappedVMK, key: rkek, label: .vmkRecovery,
                                              fields: [header.vaultID.data, header.recoveryKeyID])
            case .masterKey(let key):
                masterKey = key
            }
            let vault = try Vault(directory: directory, db: db, header: header, masterKey: masterKey, deviceID: deviceID)
            // Migrate only once the key is known to be right.
            if version < schemaVersion { try migrate(db, from: version) }
            return vault
        } catch {
            db.close()
            throw error
        }
    }

    /// Convenience for tests and tools: derives the KEK and opens in one step.
    public static func open(in directory: URL, passphrase: String, deviceSecret: SecretBytes, deviceID: UUID) throws(VaultError) -> Vault {
        let header = try readHeader(in: directory)
        let key = try PassphraseKey.derive(passphrase: passphrase, deviceSecret: deviceSecret, kdf: header.kdf, vaultID: header.vaultID)
        return try open(in: directory, unlocking: .passphraseKey(key.kek), deviceID: deviceID)
    }

    private init(directory: URL, db: SQLiteDatabase, header: VaultHeader, masterKey: SecretBytes, deviceID: UUID) throws(VaultError) {
        self.directory = directory
        self.db = db
        self.header = header
        self.vaultID = header.vaultID
        self.masterKey = masterKey
        self.deviceID = deviceID

        var keys = [UUID: (epoch: UInt32, key: SecretBytes)]()
        for row in try db.rows("SELECT space_id, key_epoch, wrapped_key FROM space_keys") {
            let record = try Self.spaceKeyRecord(row)
            // Unwrapping with the wrong master key fails here, which is how a
            // bad `.masterKey` unlock is detected.
            let key = try RecordCrypto.unwrapSpaceKey(record, masterKey: masterKey, vaultID: header.vaultID)
            if let existing = keys[record.spaceID], existing.epoch > record.keyEpoch { continue }
            keys[record.spaceID] = (record.keyEpoch, key)
        }
        guard let firstSpace = try db.rows("SELECT space_id FROM space_keys ORDER BY rowid LIMIT 1").first?.first?.blob,
              let defaultSpace = UUID(data: firstSpace) else {
            throw .corrupted("vault has no space")
        }
        self.spaceKeys = keys
        self.defaultSpaceID = defaultSpace

        let maxHLC = try db.rows("SELECT MAX(m) FROM (SELECT MAX(hlc) AS m FROM revisions UNION ALL SELECT MAX(updated_hlc) FROM items)")
            .first?.first?.int64 ?? 0
        self.clock = HybridLogicalClock(last: HLCTimestamp(rawValue: UInt64(max(0, maxHLC))))
    }

    deinit { db.close() }

    /// Closes the database. The object must not be used afterwards.
    public func close() { db.close() }

    public var isOpen: Bool { db.isOpen }

    /// Folds the write-ahead log into the main file.
    public func checkpoint() { db.checkpoint() }

    // MARK: Creating

    /// Creates a new, empty vault with one default Space.
    public static func create(
        in directory: URL,
        passphraseKey: PassphraseKey,
        recoveryPhrase: RecoveryPhrase,
        deviceID: UUID
    ) throws(VaultError) -> Vault {
        let masterKey = SecretBytes(randomCount: 32)
        let spaceID = UUID()
        let spaceKey = SecretBytes(randomCount: 32)
        let spaceRecord = SpaceKeyRecord(
            spaceID: spaceID, keyEpoch: 1,
            wrappedKey: RecordCrypto.wrapSpaceKey(spaceKey, masterKey: masterKey, vaultID: passphraseKey.vaultID, spaceID: spaceID, epoch: 1)
        )
        return try initialize(in: directory, passphraseKey: passphraseKey, masterKey: masterKey,
                              recoveryPhrase: recoveryPhrase, spaceKeys: [spaceRecord], items: [], revisions: [],
                              deviceID: deviceID)
    }

    /// Creates a local vault from a decrypted backup. The vault keeps its ID,
    /// master key and Recovery Key; only the passphrase wrapping is new.
    public static func restore(
        from contents: BackupContents,
        in directory: URL,
        passphraseKey: PassphraseKey,
        deviceID: UUID,
        attachmentsCopied: Bool = false
    ) throws(VaultError) -> Vault {
        guard passphraseKey.vaultID == contents.header.vaultID else { throw .vaultMismatch }
        guard !exists(in: directory) else { throw .invalidArgument("a vault already exists in \(directory.lastPathComponent)") }
        // Attachment files first, streamed and hash-checked (unless the
        // caller already did, off the main actor). If anything fails, the
        // half-made vault is removed, attachments included.
        do {
            if !attachmentsCopied { try contents.copyBlobs(into: directory) }
            for blob in contents.blobs where !FileManager.default.fileExists(atPath: BlobFiles.url(blob.id, in: directory).path) {
                throw VaultError.notFound("attachment file \(blob.id)")
            }
        } catch {
            try? FileManager.default.removeItem(at: BlobFiles.directory(in: directory))
            throw (error as? VaultError) ?? .io("could not restore attachments: \(error.localizedDescription)")
        }
        return try initialize(in: directory, passphraseKey: passphraseKey, masterKey: contents.masterKey,
                              recoveryPhrase: nil, recoveryWrap: (contents.header.recoveryKeyID, contents.header.recoveryWrappedVMK),
                              spaceKeys: contents.spaceKeys, items: contents.items, revisions: contents.revisions,
                              blobs: contents.blobs, revisionBlobs: contents.revisionBlobs,
                              deviceID: deviceID)
    }

    private static func initialize(
        in directory: URL,
        passphraseKey: PassphraseKey,
        masterKey: SecretBytes,
        recoveryPhrase: RecoveryPhrase?,
        recoveryWrap: (id: Data, wrapped: Data)? = nil,
        spaceKeys: [SpaceKeyRecord],
        items: [ItemRecord],
        revisions: [RevisionRecord],
        blobs: [BlobRecord] = [],
        revisionBlobs: [UUID: [UUID]] = [:],
        deviceID: UUID
    ) throws(VaultError) -> Vault {
        guard !exists(in: directory) else { throw .invalidArgument("a vault already exists in \(directory.lastPathComponent)") }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw .io("could not create vault directory: \(error.localizedDescription)")
        }
        let vaultID = passphraseKey.vaultID
        let passphraseWrapped = Envelope.seal(masterKey, key: passphraseKey.kek, label: .vmkPassphrase,
                                              fields: [vaultID.data, passphraseKey.kdf.encoded])
        let recovery: (id: Data, wrapped: Data)
        if let recoveryPhrase {
            recovery = wrapForRecovery(masterKey: masterKey, phrase: recoveryPhrase, vaultID: vaultID)
        } else if let recoveryWrap {
            recovery = recoveryWrap
        } else {
            throw .invalidArgument("a recovery phrase or existing recovery wrap is required")
        }

        let url = databaseURL(in: directory)
        let db = try SQLiteDatabase(url: url, create: true)
        do throws(VaultError) {
            try db.transaction { () throws(VaultError) in
                try db.execute(schemaSQL)
                try db.run("""
                    INSERT INTO vault (singleton, vault_id, kdf_algorithm, kdf_ops_limit, kdf_mem_limit, kdf_salt,
                                       passphrase_wrapped_vmk, recovery_key_id, recovery_wrapped_vmk, created_ms)
                    VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [
                        .blob(vaultID.data), .integer(Int64(passphraseKey.kdf.algorithm)),
                        .integer(Int64(passphraseKey.kdf.opsLimit)), .integer(Int64(passphraseKey.kdf.memLimitBytes)),
                        .blob(passphraseKey.kdf.salt), .blob(passphraseWrapped), .blob(recovery.id), .blob(recovery.wrapped),
                        .integer(Int64(HybridLogicalClock.currentMilliseconds())),
                    ])
                for record in spaceKeys {
                    try db.run("INSERT INTO space_keys (space_id, key_epoch, wrapped_key) VALUES (?, ?, ?)",
                               [.blob(record.spaceID.data), .integer(Int64(record.keyEpoch)), .blob(record.wrappedKey)])
                }
                for record in items {
                    try insert(item: record, into: db)
                }
                for record in revisions {
                    try insert(revision: record, into: db)
                }
                let createdHLC = Int64(HybridLogicalClock.currentMilliseconds() << 16)
                for blob in blobs {
                    try insert(blob: blob, createdHLC: createdHLC, into: db)
                }
                for (revisionID, blobIDs) in revisionBlobs {
                    for blobID in Set(blobIDs) {
                        try db.run("INSERT INTO revision_blobs (revision_id, blob_id) VALUES (?, ?)", [.blob(revisionID.data), .blob(blobID.data)])
                    }
                }
            }
            let header = try loadHeader(db)
            let vault = try Vault(directory: directory, db: db, header: header, masterKey: masterKey, deviceID: deviceID)
            // Verify every restored revision decrypts before declaring success.
            if !revisions.isEmpty { _ = try vault.allItems() }
            return vault
        } catch {
            db.close()
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + "-wal"))
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + "-shm"))
            try? FileManager.default.removeItem(at: BlobFiles.directory(in: directory))
            throw error
        }
    }

    private static func wrapForRecovery(masterKey: SecretBytes, phrase: RecoveryPhrase, vaultID: UUID) -> (id: Data, wrapped: Data) {
        let id = KeyDerivation.recoveryKeyID(recoveryKey: phrase.key, vaultID: vaultID)
        let rkek = KeyDerivation.recoveryKEK(recoveryKey: phrase.key, vaultID: vaultID)
        let wrapped = Envelope.seal(masterKey, key: rkek, label: .vmkRecovery, fields: [vaultID.data, id])
        return (id, wrapped)
    }

    // MARK: Keys

    /// A copy of the master key, for storing behind Face ID.
    public func masterKeyCopy() -> SecretBytes {
        SecretBytes(copying: masterKey)
    }

    /// Re-wraps the master key under a new passphrase key (new passphrase,
    /// new KDF parameters or new device secret). `passphraseKey` must have
    /// been derived with this vault's ID.
    public func setPassphrase(_ passphraseKey: PassphraseKey) throws(VaultError) {
        guard passphraseKey.vaultID == vaultID else { throw .vaultMismatch }
        let wrapped = Envelope.seal(masterKey, key: passphraseKey.kek, label: .vmkPassphrase,
                                    fields: [vaultID.data, passphraseKey.kdf.encoded])
        try db.run("""
            UPDATE vault SET kdf_algorithm = ?, kdf_ops_limit = ?, kdf_mem_limit = ?, kdf_salt = ?, passphrase_wrapped_vmk = ?
            WHERE singleton = 1
            """, [.integer(Int64(passphraseKey.kdf.algorithm)), .integer(Int64(passphraseKey.kdf.opsLimit)),
                  .integer(Int64(passphraseKey.kdf.memLimitBytes)), .blob(passphraseKey.kdf.salt), .blob(wrapped)])
        header = try Self.loadHeader(db)
    }

    /// Replaces the master key and the Recovery Key together, so the old
    /// Recovery Key (and any old backup header it could unlock) can't open
    /// anything written from now on. Space keys are re-wrapped under the new
    /// master key; note contents don't change. The backup key is derived from
    /// the master key, so later backups are encrypted under a new key too.
    ///
    /// Needs the current passphrase (as a key derived with this vault's
    /// header) to re-wrap the new master key for this device.
    ///
    /// `newRecoveryPhrase` lets the app show and confirm the new words before
    /// anything changes.
    @discardableResult
    public func rotateKeys(
        currentPassphraseKey passphraseKey: PassphraseKey,
        newRecoveryPhrase phrase: RecoveryPhrase = .generate()
    ) throws(VaultError) -> RecoveryPhrase {
        guard passphraseKey.vaultID == vaultID, passphraseKey.kdf == header.kdf,
              checkPassphraseKey(passphraseKey.kek) else { throw .authenticationFailed }
        let newMasterKey = SecretBytes(randomCount: 32)
        let recovery = Self.wrapForRecovery(masterKey: newMasterKey, phrase: phrase, vaultID: vaultID)
        let passphraseWrapped = Envelope.seal(newMasterKey, key: passphraseKey.kek, label: .vmkPassphrase,
                                              fields: [vaultID.data, passphraseKey.kdf.encoded])
        var rewrapped = [SpaceKeyRecord]()
        for row in try db.rows("SELECT space_id, key_epoch, wrapped_key FROM space_keys") {
            let record = try Self.spaceKeyRecord(row)
            let key = try RecordCrypto.unwrapSpaceKey(record, masterKey: masterKey, vaultID: vaultID)
            rewrapped.append(SpaceKeyRecord(
                spaceID: record.spaceID, keyEpoch: record.keyEpoch,
                wrappedKey: RecordCrypto.wrapSpaceKey(key, masterKey: newMasterKey, vaultID: vaultID,
                                                      spaceID: record.spaceID, epoch: record.keyEpoch)
            ))
        }
        try db.transaction { () throws(VaultError) in
            for record in rewrapped {
                try db.run("UPDATE space_keys SET wrapped_key = ? WHERE space_id = ? AND key_epoch = ?",
                           [.blob(record.wrappedKey), .blob(record.spaceID.data), .integer(Int64(record.keyEpoch))])
            }
            try db.run("""
                UPDATE vault SET passphrase_wrapped_vmk = ?, recovery_key_id = ?, recovery_wrapped_vmk = ?
                WHERE singleton = 1
                """, [.blob(passphraseWrapped), .blob(recovery.id), .blob(recovery.wrapped)])
        }
        masterKey = newMasterKey
        header = try Self.loadHeader(db)
        return phrase
    }

    /// True if `kek` (from `PassphraseKey.derive` with this vault's header)
    /// unwraps the master key, i.e. the passphrase is the current one.
    public func checkPassphraseKey(_ kek: SecretBytes) -> Bool {
        guard let unwrapped = try? Envelope.open(header.passphraseWrappedVMK, key: kek, label: .vmkPassphrase,
                                                 fields: [vaultID.data, header.kdf.encoded]) else { return false }
        return unwrapped.constantTimeEquals(masterKey)
    }

    /// True if `phrase` is this vault's current Recovery Key.
    public func matches(_ phrase: RecoveryPhrase) -> Bool {
        guard KeyDerivation.recoveryKeyID(recoveryKey: phrase.key, vaultID: vaultID) == header.recoveryKeyID else { return false }
        let rkek = KeyDerivation.recoveryKEK(recoveryKey: phrase.key, vaultID: vaultID)
        guard let unwrapped = try? Envelope.open(header.recoveryWrappedVMK, key: rkek, label: .vmkRecovery,
                                                 fields: [vaultID.data, header.recoveryKeyID]) else { return false }
        return unwrapped.constantTimeEquals(masterKey)
    }

    // MARK: Items

    /// Decrypts the current content of every item that isn't deleted.
    public func allItems() throws(VaultError) -> [Item] {
        var items = [Item]()
        for row in try db.rows("SELECT \(Self.itemColumns) FROM items WHERE deleted = 0") {
            // Item types added by a newer version are skipped, not fatal.
            guard let type = row[2].int64, ItemType(rawValue: UInt8(clamping: type)) != nil else { continue }
            if let item = try decryptCurrent(try Self.itemRecord(row)) { items.append(item) }
        }
        return items
    }

    /// Like `allItems()`, but one unreadable item (damaged, or written by a
    /// newer version) doesn't hide the rest. Returns the IDs it couldn't read.
    public func readableItems() throws(VaultError) -> (items: [Item], unreadable: [UUID]) {
        var items = [Item]()
        var unreadable = [UUID]()
        for row in try db.rows("SELECT \(Self.itemColumns) FROM items WHERE deleted = 0") {
            guard let type = row[2].int64, ItemType(rawValue: UInt8(clamping: type)) != nil else { continue }
            do throws(VaultError) {
                if let item = try decryptCurrent(try Self.itemRecord(row)) { items.append(item) }
            } catch {
                if let data = row[0].blob, let id = UUID(data: data) { unreadable.append(id) }
            }
        }
        return (items, unreadable)
    }

    public func item(_ id: UUID) throws(VaultError) -> Item {
        let record = try itemRecord(id)
        guard !record.deleted, let item = try decryptCurrent(record) else { throw .notFound("item \(id)") }
        return item
    }

    /// Creates an item. With `commit: false` the first revision is a draft,
    /// so an abandoned empty note can be discarded without leaving history.
    @discardableResult
    public func create(_ content: ItemContent, commit: Bool) throws(VaultError) -> Item {
        let itemID = UUID()
        let hlc = clock.now()
        return try db.transaction { () throws(VaultError) -> Item in
            try Self.insert(item: ItemRecord(itemID: itemID, spaceID: defaultSpaceID, itemType: content.type,
                                             headRevisionID: nil, draftRevisionID: nil, deleted: false,
                                             updatedHLC: hlc.rawValue), into: db)
            let revisionID = try writeRevision(itemID: itemID, spaceID: defaultSpaceID, content: content, parent: nil, committed: commit)
            try db.run("UPDATE items SET \(commit ? "head_revision_id" : "draft_revision_id") = ? WHERE item_id = ?",
                       [.blob(revisionID.data), .blob(itemID.data)])
            return Item(id: itemID, type: content.type, content: content, currentRevisionID: revisionID, hasUncommittedDraft: !commit)
        }
    }

    /// Replaces the item's working draft. Each save gets a fresh revision ID;
    /// the previous draft row is removed (drafts are never part of history).
    @discardableResult
    public func saveDraft(_ id: UUID, _ content: ItemContent) throws(VaultError) -> Item {
        var record = try itemRecord(id)
        guard record.itemType == content.type else { throw .invalidArgument("item type cannot change") }
        guard !record.deleted else { throw .notFound("item \(id) is deleted") }
        return try db.transaction { () throws(VaultError) -> Item in
            let previousDraft = record.draftRevisionID
            let revisionID = try writeRevision(itemID: id, spaceID: record.spaceID, content: content,
                                               parent: record.headRevisionID, committed: false)
            record.draftRevisionID = revisionID
            try db.run("UPDATE items SET draft_revision_id = ? WHERE item_id = ?", [.blob(revisionID.data), .blob(id.data)])
            if let previousDraft {
                try db.run("DELETE FROM revisions WHERE revision_id = ?", [.blob(previousDraft.data)])
            }
            return Item(id: id, type: record.itemType, content: content, currentRevisionID: revisionID, hasUncommittedDraft: true)
        }
    }

    /// Promotes the working draft to a committed revision. No-op without a draft.
    public func commitDraft(_ id: UUID) throws(VaultError) {
        let record = try itemRecord(id)
        guard let draft = record.draftRevisionID else { return }
        let hlc = clock.now()
        try db.transaction { () throws(VaultError) in
            try db.run("UPDATE revisions SET committed = 1 WHERE revision_id = ?", [.blob(draft.data)])
            try db.run("UPDATE items SET head_revision_id = ?, draft_revision_id = NULL, updated_hlc = ? WHERE item_id = ?",
                       [.blob(draft.data), .integer(Int64(hlc.rawValue)), .blob(id.data)])
        }
    }

    public func commitAllDrafts() throws(VaultError) {
        for row in try db.rows("SELECT item_id FROM items WHERE draft_revision_id IS NOT NULL AND \(Self.knownTypes)") {
            if let data = row[0].blob, let id = UUID(data: data) { try commitDraft(id) }
        }
    }

    /// Writes and commits new content in one step (used for folders).
    @discardableResult
    public func update(_ id: UUID, _ content: ItemContent) throws(VaultError) -> Item {
        var item = try saveDraft(id, content)
        try commitDraft(id)
        item = Item(id: item.id, type: item.type, content: content, currentRevisionID: item.currentRevisionID, hasUncommittedDraft: false)
        return item
    }

    /// Marks an item deleted. Its history is kept (and backed up) so the
    /// deletion can be undone by a future "Recently Deleted" view or restore.
    public func delete(_ id: UUID) throws(VaultError) {
        try commitDraft(id)
        let hlc = clock.now()
        try db.run("UPDATE items SET deleted = 1, updated_hlc = ? WHERE item_id = ?", [.integer(Int64(hlc.rawValue)), .blob(id.data)])
    }

    /// Removes an item that was never committed (for example a new note left
    /// empty). Refuses items that have history.
    public func discardUncommitted(_ id: UUID) throws(VaultError) {
        let record = try itemRecord(id)
        guard record.headRevisionID == nil else { throw .invalidArgument("item has committed history") }
        try db.transaction { () throws(VaultError) in
            try db.run("DELETE FROM revisions WHERE item_id = ?", [.blob(id.data)])
            try db.run("DELETE FROM items WHERE item_id = ?", [.blob(id.data)])
        }
    }

    // MARK: Recently Deleted

    /// Deleted items that haven't been erased, most recently deleted first.
    /// An item whose content can't be read is left out (it's still erased on
    /// schedule by `eraseDeleted(before:)`).
    public func deletedItems() throws(VaultError) -> [DeletedItem] {
        var result = [DeletedItem]()
        for row in try db.rows("""
            SELECT \(Self.itemColumns) FROM items
            WHERE deleted = 1 AND head_revision_id IS NOT NULL AND \(Self.knownTypes)
            """) {
            // One damaged row doesn't hide the others.
            do throws(VaultError) {
                let record = try Self.itemRecord(row)
                if let item = try decryptCurrent(record) {
                    result.append(DeletedItem(item: item, deletedAt: HLCTimestamp(rawValue: record.updatedHLC)))
                }
            } catch {
                continue
            }
        }
        return result.sorted { ($0.deletedAt, $0.id.uuidString) > ($1.deletedAt, $1.id.uuidString) }
    }

    /// Brings back a deleted item that hasn't been erased.
    public func restoreDeleted(_ id: UUID) throws(VaultError) {
        let record = try itemRecord(id)
        guard record.deleted, record.headRevisionID != nil else { throw .notFound("deleted item \(id)") }
        let hlc = clock.now()
        try db.run("UPDATE items SET deleted = 0, updated_hlc = ? WHERE item_id = ?", [.integer(Int64(hlc.rawValue)), .blob(id.data)])
    }

    /// Erases a deleted item for good. Every revision is removed (the
    /// database overwrites deleted content with zeros); only a bare
    /// tombstone row is kept, with no content, so a future sync knows the item
    /// was erased and doesn't bring it back. Older backup generations still
    /// hold it until they expire. Refuses items that aren't deleted.
    public func erase(_ id: UUID) throws(VaultError) {
        let record = try itemRecord(id)
        guard record.deleted else { throw .invalidArgument("only deleted items can be erased") }
        let hlc = clock.now()
        try db.transaction { () throws(VaultError) in
            try db.run("UPDATE items SET head_revision_id = NULL, draft_revision_id = NULL, updated_hlc = ? WHERE item_id = ?",
                       [.integer(Int64(hlc.rawValue)), .blob(id.data)])
            try db.run("DELETE FROM revisions WHERE item_id = ?", [.blob(id.data)])
        }
    }

    /// Erases every item deleted before `cutoffMs` (Unix milliseconds).
    /// Returns how many were erased.
    @discardableResult
    public func eraseDeleted(before cutoffMs: UInt64) throws(VaultError) -> Int {
        let cutoff = HLCTimestamp(milliseconds: cutoffMs, counter: 0).rawValue
        guard Int64(exactly: cutoff) != nil else { return 0 }
        let ids = try db.rows("""
            SELECT item_id FROM items
            WHERE deleted = 1 AND head_revision_id IS NOT NULL AND \(Self.knownTypes) AND updated_hlc < ?
            """, [.integer(Int64(cutoff))]).compactMap { row in row[0].blob.flatMap(UUID.init(data:)) }
        for id in ids { try erase(id) }
        return ids.count
    }

    // MARK: History

    public func revisions(of id: UUID) throws(VaultError) -> [RevisionInfo] {
        try db.rows("SELECT \(Self.revisionColumns) FROM revisions WHERE item_id = ? ORDER BY hlc DESC", [.blob(id.data)])
            .map { row throws(VaultError) in
                let r = try Self.revisionRecord(row)
                return RevisionInfo(revisionID: r.revisionID, parentRevisionID: r.parentRevisionID, deviceID: r.deviceID,
                                    hlc: HLCTimestamp(rawValue: r.hlc), committed: r.committed)
            }
    }

    public func content(of id: UUID, revision revisionID: UUID) throws(VaultError) -> ItemContent {
        let record = try itemRecord(id)
        guard let row = try db.rows("SELECT \(Self.revisionColumns) FROM revisions WHERE revision_id = ? AND item_id = ?",
                                    [.blob(revisionID.data), .blob(id.data)]).first else {
            throw .notFound("revision \(revisionID)")
        }
        return try decrypt(try Self.revisionRecord(row), item: record, revisionID: revisionID)
    }

    /// Applies the retention policy to every item. Returns how many revisions were removed.
    @discardableResult
    public func pruneRevisions(policy: RetentionPolicy = .standard, nowMs: UInt64 = HybridLogicalClock.currentMilliseconds()) throws(VaultError) -> Int {
        var removed = 0
        for itemRow in try db.rows("SELECT \(Self.itemColumns) FROM items WHERE \(Self.knownTypes)") {
            let item = try Self.itemRecord(itemRow)
            let committed = try db.rows("SELECT revision_id, hlc FROM revisions WHERE item_id = ? AND committed = 1",
                                        [.blob(item.itemID.data)])
                .compactMap { row -> (id: UUID, hlc: HLCTimestamp)? in
                    guard let data = row[0].blob, let id = UUID(data: data), let hlc = row[1].int64 else { return nil }
                    return (id, HLCTimestamp(rawValue: UInt64(hlc)))
                }
            let prune = policy.revisionsToPrune(committed, head: item.headRevisionID, nowMs: nowMs)
            for id in prune {
                removed += try db.run("DELETE FROM revisions WHERE revision_id = ?", [.blob(id.data)])
            }
        }
        return removed
    }

    // MARK: Attachments

    /// The folder holding this vault's encrypted attachment files.
    public var blobsDirectory: URL { BlobFiles.directory(in: directory) }

    /// Records attachment files written with `BlobFiles.write` and commits
    /// `content` (which refers to them) as a new revision, in one transaction.
    /// If it fails, nothing is recorded and the caller deletes the files.
    @discardableResult
    public func update(_ id: UUID, _ content: ItemContent, adding blobs: [BlobRecord]) throws(VaultError) -> Item {
        let record = try itemRecord(id)
        guard record.itemType == content.type else { throw .invalidArgument("item type cannot change") }
        guard !record.deleted else { throw .notFound("item \(id) is deleted") }
        for blob in blobs {
            guard FileManager.default.fileExists(atPath: BlobFiles.url(blob.id, in: directory).path) else {
                throw .notFound("attachment file \(blob.id)")
            }
        }
        let hlc = clock.now()
        return try db.transaction { () throws(VaultError) -> Item in
            for blob in blobs {
                try Self.insert(blob: blob, createdHLC: Int64(hlc.rawValue), into: db)
            }
            let revisionID = try writeRevision(itemID: id, spaceID: record.spaceID, content: content,
                                               parent: record.headRevisionID, committed: true)
            try db.run("UPDATE items SET head_revision_id = ?, draft_revision_id = NULL WHERE item_id = ?",
                       [.blob(revisionID.data), .blob(id.data)])
            if let draft = record.draftRevisionID {
                try db.run("DELETE FROM revisions WHERE revision_id = ?", [.blob(draft.data)])
            }
            return Item(id: id, type: record.itemType, content: content, currentRevisionID: revisionID, hasUncommittedDraft: false)
        }
    }

    /// Every recorded attachment file.
    public func blobRecords() throws(VaultError) -> [BlobRecord] {
        try db.rows("SELECT blob_id, byte_count, hash FROM blobs").map { row throws(VaultError) in try Self.blobRecord(row) }
    }

    /// Deletes attachment files no revision uses any more (after retention,
    /// erasing, or removing an attachment whose revisions have gone), and
    /// files that were never recorded or are leftovers of an interrupted
    /// write, once they're older than `BlobFiles.orphanGracePeriod`.
    /// `excluding` protects blobs a running backup is still copying.
    /// Returns how many files were deleted.
    @discardableResult
    public func collectGarbage(excluding: Set<UUID> = [], nowMs: UInt64 = HybridLogicalClock.currentMilliseconds()) throws(VaultError) -> Int {
        var removed = 0
        let unused = try db.rows("SELECT blob_id FROM blobs WHERE blob_id NOT IN (SELECT blob_id FROM revision_blobs)")
            .compactMap { row in row[0].blob.flatMap(UUID.init(data:)) }
            .filter { !excluding.contains($0) }
        for id in unused {
            try db.run("DELETE FROM blobs WHERE blob_id = ?", [.blob(id.data)])
            if (try? FileManager.default.removeItem(at: BlobFiles.url(id, in: directory))) != nil { removed += 1 }
        }
        let recorded = Set(try blobRecords().map(\.id))
        let folder = blobsDirectory
        let cutoff = Date(timeIntervalSince1970: Double(nowMs) / 1000 - BlobFiles.orphanGracePeriod)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let url = folder.appendingPathComponent(name)
            if let id = BlobFiles.id(fromFileName: name) {
                guard !recorded.contains(id), !excluding.contains(id) else { continue }
            } else if !(name.hasPrefix(".") && name.hasSuffix(".tmp")) {
                continue
            }
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  modified <= cutoff else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    private static func blobRecord(_ row: [SQLValue]) throws(VaultError) -> BlobRecord {
        guard let size = row[1].int64, let hash = row[2].blob else { throw .corrupted("attachment row") }
        return BlobRecord(id: try uuid(row[0]), byteCount: size, hash: hash)
    }

    // MARK: Backups

    /// Everything a backup needs, as ciphertext, plus the backup key. Safe to
    /// hand to a background task. Drafts are excluded: commit first.
    public func backupSnapshot() throws(VaultError) -> BackupSnapshot {
        let spaceKeys = try db.rows("SELECT space_id, key_epoch, wrapped_key FROM space_keys").map { row throws(VaultError) in
            try Self.spaceKeyRecord(row)
        }
        let items = try db.rows("SELECT \(Self.itemColumns) FROM items WHERE head_revision_id IS NOT NULL AND \(Self.knownTypes)")
            .map { row throws(VaultError) in
                var record = try Self.itemRecord(row)
                record.draftRevisionID = nil
                return record
            }
        let revisions = try db.rows("""
            SELECT \(Self.revisionColumns) FROM revisions WHERE committed = 1
            AND item_id IN (SELECT item_id FROM items WHERE head_revision_id IS NOT NULL AND \(Self.knownTypes))
            """).map { row throws(VaultError) in
            try Self.revisionRecord(row)
        }
        // Attachment files used by the revisions being backed up.
        var revisionBlobs = [UUID: [UUID]]()
        let included = Set(revisions.map(\.revisionID))
        for row in try db.rows("SELECT revision_id, blob_id FROM revision_blobs") {
            let revisionID = try Self.uuid(row[0])
            guard included.contains(revisionID) else { continue }
            revisionBlobs[revisionID, default: []].append(try Self.uuid(row[1]))
        }
        let used = Set(revisionBlobs.values.joined())
        let blobs = try blobRecords().filter { used.contains($0.id) }.sorted { $0.id.uuidString < $1.id.uuidString }
        return BackupSnapshot(
            vaultID: vaultID,
            deviceID: deviceID,
            recoveryKeyID: header.recoveryKeyID,
            recoveryWrappedVMK: header.recoveryWrappedVMK,
            backupKey: KeyDerivation.backupKey(masterKey: masterKey, vaultID: vaultID),
            spaceKeys: spaceKeys,
            items: items,
            revisions: revisions,
            blobs: blobs,
            revisionBlobs: revisionBlobs.mapValues { $0.sorted { $0.uuidString < $1.uuidString } },
            blobsDirectory: blobsDirectory
        )
    }

    /// Lists everything in the vault, reading every attachment file, to compare with the archive it was restored
    /// from. Unlike `backupSnapshot()` it leaves nothing out, so anything extra shows up as a difference.
    public func migrationInventory() throws(VaultError) -> MigrationInventory {
        let spaceKeys = try db.rows("SELECT space_id, key_epoch, wrapped_key FROM space_keys").map { row throws(VaultError) in
            try Self.spaceKeyRecord(row)
        }
        let items = try db.rows("SELECT \(Self.itemColumns) FROM items").map { row throws(VaultError) in try Self.itemRecord(row) }
        let revisions = try db.rows("SELECT \(Self.revisionColumns) FROM revisions").map { row throws(VaultError) in
            try Self.revisionRecord(row)
        }
        var revisionBlobs = [UUID: [UUID]]()
        for row in try db.rows("SELECT revision_id, blob_id FROM revision_blobs") {
            revisionBlobs[try Self.uuid(row[0]), default: []].append(try Self.uuid(row[1]))
        }
        return MigrationInventory(
            header: (vaultID, header.recoveryKeyID, header.recoveryWrappedVMK), masterKey: masterKey,
            spaceKeys: spaceKeys, items: items, revisions: revisions, blobs: try blobRecords(), revisionBlobs: revisionBlobs
        ) { id, body in
            let handle = try FileHandle(forReadingFrom: BlobFiles.url(id, in: directory))
            defer { try? handle.close() }
            try body { try handle.read(upToCount: $0) ?? Data() }
        }
    }

    /// True while nothing was ever written in this vault, not even a note that was later erased.
    public func isUnused() throws(VaultError) -> Bool {
        try db.rows("SELECT 1 FROM items LIMIT 1").isEmpty
    }

    /// True if anything changed after `hlc` (used to skip redundant backups).
    public func hasChanges(since hlc: HLCTimestamp) throws(VaultError) -> Bool {
        let latest = try db.rows("SELECT MAX(updated_hlc) FROM items").first?.first?.int64 ?? 0
        return UInt64(max(0, latest)) > hlc.rawValue
    }

    public var latestChange: HLCTimestamp {
        let latest = (try? db.rows("SELECT MAX(updated_hlc) FROM items").first?.first?.int64) ?? 0
        return HLCTimestamp(rawValue: UInt64(max(0, latest)))
    }

    // MARK: Private helpers

    private func writeRevision(itemID: UUID, spaceID: UUID, content: ItemContent, parent: UUID?, committed: Bool) throws(VaultError) -> UUID {
        guard let space = spaceKeys[spaceID] else { throw .notFound("space key") }
        let revisionID = UUID()
        let hlc = clock.now()
        let sealed = try RecordCrypto.sealRevision(content, itemID: itemID, revisionID: revisionID, spaceID: spaceID,
                                                   epoch: space.epoch, spaceKey: space.key)
        try Self.insert(revision: RevisionRecord(revisionID: revisionID, itemID: itemID, parentRevisionID: parent,
                                                 deviceID: deviceID, hlc: hlc.rawValue, committed: committed,
                                                 keyEpoch: space.epoch, wrappedDEK: sealed.wrappedDEK, content: sealed.content),
                        into: db)
        // Which attachment files this revision uses. The foreign key refuses
        // a reference to a blob that was never recorded.
        if case .note(let note) = content {
            for blobID in Set(note.blobIDs) {
                try db.run("INSERT INTO revision_blobs (revision_id, blob_id) VALUES (?, ?)", [.blob(revisionID.data), .blob(blobID.data)])
            }
        }
        if committed {
            try db.run("UPDATE items SET updated_hlc = ? WHERE item_id = ?", [.integer(Int64(hlc.rawValue)), .blob(itemID.data)])
        }
        return revisionID
    }

    private func decryptCurrent(_ record: ItemRecord) throws(VaultError) -> Item? {
        guard let revisionID = record.draftRevisionID ?? record.headRevisionID else { return nil }
        guard let row = try db.rows("SELECT \(Self.revisionColumns) FROM revisions WHERE revision_id = ? AND item_id = ?",
                                    [.blob(revisionID.data), .blob(record.itemID.data)]).first else {
            throw .corrupted("missing revision for item \(record.itemID)")
        }
        let content = try decrypt(try Self.revisionRecord(row), item: record, revisionID: revisionID)
        return Item(id: record.itemID, type: record.itemType, content: content, currentRevisionID: revisionID,
                    hasUncommittedDraft: record.draftRevisionID != nil)
    }

    private func decrypt(_ revision: RevisionRecord, item: ItemRecord, revisionID: UUID) throws(VaultError) -> ItemContent {
        let key = try spaceKey(item.spaceID, epoch: revision.keyEpoch)
        return try RecordCrypto.openRevision(revision, itemID: item.itemID, revisionID: revisionID, type: item.itemType,
                                             spaceID: item.spaceID, spaceKey: key)
    }

    private func spaceKey(_ spaceID: UUID, epoch: UInt32) throws(VaultError) -> SecretBytes {
        if let current = spaceKeys[spaceID], current.epoch == epoch { return current.key }
        guard let row = try db.rows("SELECT space_id, key_epoch, wrapped_key FROM space_keys WHERE space_id = ? AND key_epoch = ?",
                                    [.blob(spaceID.data), .integer(Int64(epoch))]).first else {
            throw .notFound("space key epoch \(epoch)")
        }
        return try RecordCrypto.unwrapSpaceKey(try Self.spaceKeyRecord(row), masterKey: masterKey, vaultID: vaultID)
    }

    private func itemRecord(_ id: UUID) throws(VaultError) -> ItemRecord {
        guard let row = try db.rows("SELECT \(Self.itemColumns) FROM items WHERE item_id = ?", [.blob(id.data)]).first else {
            throw .notFound("item \(id)")
        }
        return try Self.itemRecord(row)
    }

    /// Returns the schema version, refusing any this version can't handle.
    private static func checkSchema(_ db: SQLiteDatabase) throws(VaultError) -> Int {
        let version = try db.userVersion
        guard (1 ... schemaVersion).contains(version) else { throw .unsupportedFormat("database schema \(version)") }
        return version
    }

    /// Brings an older schema up to date in one transaction.
    private static func migrate(_ db: SQLiteDatabase, from version: Int) throws(VaultError) {
        try db.transaction { () throws(VaultError) in
            if version < 2 {
                try db.execute(blobsSchemaSQL)
            }
            try db.execute("PRAGMA user_version = \(schemaVersion)")
        }
    }

    private static func loadHeader(_ db: SQLiteDatabase) throws(VaultError) -> VaultHeader {
        guard let row = try db.rows("""
            SELECT vault_id, kdf_algorithm, kdf_ops_limit, kdf_mem_limit, kdf_salt,
                   passphrase_wrapped_vmk, recovery_key_id, recovery_wrapped_vmk, created_ms
            FROM vault WHERE singleton = 1
            """).first,
              let idData = row[0].blob, let vaultID = UUID(data: idData),
              let algorithm = row[1].int64, let ops = row[2].int64, let mem = row[3].int64, let salt = row[4].blob,
              let passphraseWrapped = row[5].blob, let recoveryID = row[6].blob, let recoveryWrapped = row[7].blob,
              let created = row[8].int64,
              (0 ... 255).contains(algorithm), ops > 0, mem > 0
        else { throw .corrupted("vault header") }
        return VaultHeader(
            vaultID: vaultID,
            kdf: KDFParams(unchecked: UInt64(ops), memLimitBytes: UInt64(mem), salt: salt, algorithm: UInt8(algorithm)),
            recoveryKeyID: recoveryID,
            createdMs: created,
            passphraseWrappedVMK: passphraseWrapped,
            recoveryWrappedVMK: recoveryWrapped
        )
    }

    /// Item types this version understands. Rows of other types (written by a
    /// newer version) are left alone: not shown, pruned, committed or backed up.
    static let knownTypes = "item_type IN (1, 2)"

    static let itemColumns = "item_id, space_id, item_type, head_revision_id, draft_revision_id, deleted, updated_hlc"
    static let revisionColumns = "revision_id, item_id, parent_revision_id, device_id, hlc, committed, key_epoch, wrapped_dek, content"

    private static func uuid(_ value: SQLValue) throws(VaultError) -> UUID {
        guard let data = value.blob, let id = UUID(data: data) else { throw .corrupted("bad identifier") }
        return id
    }

    private static func optionalUUID(_ value: SQLValue) throws(VaultError) -> UUID? {
        value.isNull ? nil : try uuid(value)
    }

    private static func spaceKeyRecord(_ row: [SQLValue]) throws(VaultError) -> SpaceKeyRecord {
        guard let epoch = row[1].int64, let wrapped = row[2].blob, (0 ... Int64(UInt32.max)).contains(epoch) else {
            throw .corrupted("space key row")
        }
        return SpaceKeyRecord(spaceID: try uuid(row[0]), keyEpoch: UInt32(epoch), wrappedKey: wrapped)
    }

    private static func itemRecord(_ row: [SQLValue]) throws(VaultError) -> ItemRecord {
        guard let typeValue = row[2].int64, let type = ItemType(rawValue: UInt8(clamping: typeValue)),
              let deleted = row[5].int64, let hlc = row[6].int64 else { throw .corrupted("item row") }
        return ItemRecord(itemID: try uuid(row[0]), spaceID: try uuid(row[1]), itemType: type,
                          headRevisionID: try optionalUUID(row[3]), draftRevisionID: try optionalUUID(row[4]),
                          deleted: deleted != 0, updatedHLC: UInt64(max(0, hlc)))
    }

    private static func revisionRecord(_ row: [SQLValue]) throws(VaultError) -> RevisionRecord {
        guard let hlc = row[4].int64, let committed = row[5].int64, let epoch = row[6].int64,
              let wrapped = row[7].blob, let content = row[8].blob else { throw .corrupted("revision row") }
        return RevisionRecord(revisionID: try uuid(row[0]), itemID: try uuid(row[1]), parentRevisionID: try optionalUUID(row[2]),
                              deviceID: try uuid(row[3]), hlc: UInt64(max(0, hlc)), committed: committed != 0,
                              keyEpoch: UInt32(clamping: epoch), wrappedDEK: wrapped, content: content)
    }

    private static func insert(item: ItemRecord, into db: SQLiteDatabase) throws(VaultError) {
        guard Int64(exactly: item.updatedHLC) != nil else { throw .corrupted("item timestamp out of range") }
        try db.run("""
            INSERT INTO items (item_id, space_id, item_type, head_revision_id, draft_revision_id, deleted, updated_hlc)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, [.blob(item.itemID.data), .blob(item.spaceID.data), .integer(Int64(item.itemType.rawValue)),
                  item.headRevisionID.map { .blob($0.data) } ?? .null, item.draftRevisionID.map { .blob($0.data) } ?? .null,
                  .integer(item.deleted ? 1 : 0), .integer(Int64(item.updatedHLC))])
    }

    private static func insert(blob: BlobRecord, createdHLC: Int64, into db: SQLiteDatabase) throws(VaultError) {
        guard blob.hash.count == 32, blob.byteCount >= 0 else { throw .corrupted("attachment record") }
        try db.run("INSERT INTO blobs (blob_id, byte_count, hash, created_hlc) VALUES (?, ?, ?, ?)",
                   [.blob(blob.id.data), .integer(blob.byteCount), .blob(blob.hash), .integer(createdHLC)])
    }

    private static func insert(revision: RevisionRecord, into db: SQLiteDatabase) throws(VaultError) {
        guard Int64(exactly: revision.hlc) != nil else { throw .corrupted("revision timestamp out of range") }
        try db.run("""
            INSERT INTO revisions (revision_id, item_id, parent_revision_id, device_id, hlc, committed, key_epoch, wrapped_dek, content)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.blob(revision.revisionID.data), .blob(revision.itemID.data),
                  revision.parentRevisionID.map { .blob($0.data) } ?? .null, .blob(revision.deviceID.data),
                  .integer(Int64(revision.hlc)), .integer(revision.committed ? 1 : 0), .integer(Int64(revision.keyEpoch)),
                  .blob(revision.wrappedDEK), .blob(revision.content)])
    }

    static let schemaSQL = """
        CREATE TABLE vault (
            singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
            vault_id BLOB NOT NULL,
            kdf_algorithm INTEGER NOT NULL,
            kdf_ops_limit INTEGER NOT NULL,
            kdf_mem_limit INTEGER NOT NULL,
            kdf_salt BLOB NOT NULL,
            passphrase_wrapped_vmk BLOB NOT NULL,
            recovery_key_id BLOB NOT NULL,
            recovery_wrapped_vmk BLOB NOT NULL,
            created_ms INTEGER NOT NULL
        );
        CREATE TABLE space_keys (
            space_id BLOB NOT NULL,
            key_epoch INTEGER NOT NULL,
            wrapped_key BLOB NOT NULL,
            PRIMARY KEY (space_id, key_epoch)
        );
        CREATE TABLE items (
            item_id BLOB PRIMARY KEY,
            space_id BLOB NOT NULL,
            item_type INTEGER NOT NULL,
            head_revision_id BLOB,
            draft_revision_id BLOB,
            deleted INTEGER NOT NULL DEFAULT 0,
            updated_hlc INTEGER NOT NULL
        );
        CREATE TABLE revisions (
            revision_id BLOB PRIMARY KEY,
            item_id BLOB NOT NULL REFERENCES items(item_id) ON DELETE CASCADE,
            parent_revision_id BLOB,
            device_id BLOB NOT NULL,
            hlc INTEGER NOT NULL,
            committed INTEGER NOT NULL,
            key_epoch INTEGER NOT NULL,
            wrapped_dek BLOB NOT NULL,
            content BLOB NOT NULL
        );
        CREATE INDEX revisions_by_item ON revisions (item_id, hlc);
        \(blobsSchemaSQL)
        PRAGMA user_version = 2;
        """

    /// Added in schema 2 (M3): attachment files, and which revisions use them.
    static let blobsSchemaSQL = """
        CREATE TABLE blobs (
            blob_id BLOB PRIMARY KEY,
            byte_count INTEGER NOT NULL,
            hash BLOB NOT NULL,
            created_hlc INTEGER NOT NULL
        );
        CREATE TABLE revision_blobs (
            revision_id BLOB NOT NULL REFERENCES revisions(revision_id) ON DELETE CASCADE,
            blob_id BLOB NOT NULL REFERENCES blobs(blob_id),
            PRIMARY KEY (revision_id, blob_id)
        );
        CREATE INDEX revision_blobs_by_blob ON revision_blobs (blob_id);
        """
}
