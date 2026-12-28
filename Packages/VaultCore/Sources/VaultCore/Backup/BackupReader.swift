// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Opens a backup folder or archive. Reading the header needs no key; everything
/// else needs the Recovery Key.
public final class BackupReader {
    public let header: BackupHeader
    let store: any BackupStore

    /// A backup folder (contains `darko-backup.json`).
    public convenience init(directory: URL) throws(VaultError) {
        let store = DirectoryBackupStore(root: directory, coordinatedReads: true)
        guard let header = try store.readHeader() else { throw .notFound("no Darko Notes backup in this folder") }
        self.init(header: header, store: store)
    }

    /// A single-file archive.
    public convenience init(archive data: Data) throws(VaultError) {
        let store = try ArchiveBackupStore(data: data)
        self.init(header: store.header, store: store)
    }

    /// Opens whichever kind of backup `url` points to.
    public convenience init(url: URL) throws(VaultError) {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        // An evicted archive exists only as an iCloud placeholder; the
        // coordinated read below downloads it.
        let evicted = !exists && FileManager.default.fileExists(atPath: DirectoryBackupStore.placeholderURL(for: url).path)
        guard exists || evicted else { throw .notFound(url.lastPathComponent) }
        if isDirectory.boolValue {
            try self.init(directory: url)
        } else {
            // Download it if it was evicted, then read it in place: an
            // archive with attachments can be too big for memory.
            try coordinatedDownload(url)
            let store = try ArchiveBackupStore(url: url)
            self.init(header: store.header, store: store)
        }
    }

    private init(header: BackupHeader, store: any BackupStore) {
        self.header = header
        self.store = store
    }

    public func unlock(_ phrase: RecoveryPhrase) throws(VaultError) -> UnlockedBackup {
        let vaultID = header.vaultID
        guard KeyDerivation.recoveryKeyID(recoveryKey: phrase.key, vaultID: vaultID) == header.recoveryKeyID else {
            throw .recoveryKeyMismatch
        }
        let rkek = KeyDerivation.recoveryKEK(recoveryKey: phrase.key, vaultID: vaultID)
        let masterKey = try Envelope.open(header.recoveryWrappedVMK, key: rkek, label: .vmkRecovery,
                                          fields: [vaultID.data, header.recoveryKeyID])
        return UnlockedBackup(header: header, store: store, masterKey: masterKey)
    }

    /// Opens the backup with a master key that's already known, such as one the Recovery Key unlocked on
    /// another device. The key must open the newest generation.
    public func unlock(masterKey: SecretBytes) throws(VaultError) -> UnlockedBackup {
        let backup = UnlockedBackup(header: header, store: store, masterKey: masterKey)
        guard let newest = try store.generations().last else { throw .notFound("no backup generations") }
        _ = try backup.contents(generation: newest)
        return backup
    }
}

public struct BackupVerification: Sendable {
    public struct Generation: Sendable {
        public let generation: UInt64
        public let createdMs: UInt64?
        public let itemCount: Int
        public let revisionCount: Int
        public let problems: [String]
        public var isHealthy: Bool { problems.isEmpty }
    }

    /// Oldest first.
    public let generations: [Generation]
    public var latest: Generation? { generations.last }
    /// The newest generation is complete and decrypts. Older generations may
    /// still report problems; those are listed but don't block a restore.
    public var latestIsHealthy: Bool { latest?.isHealthy ?? false }
    public var allHealthy: Bool { !generations.isEmpty && generations.allSatisfy(\.isHealthy) }
}

public final class UnlockedBackup {
    public let header: BackupHeader
    let store: any BackupStore
    /// For keeping in the Keychain once the Recovery Key has unlocked the backup.
    public let masterKey: SecretBytes
    let backupKey: SecretBytes

    init(header: BackupHeader, store: any BackupStore, masterKey: SecretBytes) {
        self.header = header
        self.store = store
        self.masterKey = masterKey
        self.backupKey = KeyDerivation.backupKey(masterKey: masterKey, vaultID: header.vaultID)
    }

    /// Generations present, oldest first.
    public func generations() throws(VaultError) -> [UInt64] {
        try store.generations()
    }

    /// Decrypts one generation (the newest that opens, by default).
    public func contents(generation requested: UInt64? = nil) throws(VaultError) -> BackupContents {
        let candidates: [UInt64]
        if let requested {
            candidates = [requested]
        } else {
            candidates = try store.generations().reversed()
        }
        var lastError = VaultError.notFound("no backup generations")
        for generation in candidates {
            do throws(VaultError) {
                let manifest = try manifest(generation)
                var revisions = [RevisionRecord]()
                for entry in manifest.revisions {
                    revisions.append(try object(entry))
                }
                let blobs = try manifest.blobRecords()
                let present = try store.blobIDs()
                guard blobs.allSatisfy({ present.contains($0.id) }) else { throw VaultError.corrupted("backup is missing an attachment file") }
                return BackupContents(header: header, generation: generation, createdMs: manifest.createdMs, masterKey: masterKey,
                                      spaceKeys: manifest.spaceKeys, items: manifest.items, revisions: revisions,
                                      blobs: blobs, revisionBlobs: try Self.revisionBlobs(manifest, blobs: blobs), store: store)
            } catch {
                lastError = error
                if requested != nil { break }
            }
        }
        throw lastError
    }

    /// Which attachment files each revision uses, checked against the
    /// manifest's list.
    static func revisionBlobs(_ manifest: BackupManifest, blobs: [BlobRecord]) throws(VaultError) -> [UUID: [UUID]] {
        let listed = Set(blobs.map(\.id))
        var result = [UUID: [UUID]]()
        for entry in manifest.revisions {
            guard let ids = entry.blobIDs, !ids.isEmpty else { continue }
            guard ids.allSatisfy(listed.contains) else { throw .corrupted("a revision uses an attachment the manifest doesn't list") }
            result[entry.revisionID] = ids
        }
        return result
    }

    /// Checks every generation: the manifest decrypts, every object exists,
    /// matches its recorded hash and decrypts, every attachment file exists
    /// and matches its hash, and every current note decrypts and has its
    /// attachments in the backup.
    public func verify() -> BackupVerification {
        let generationList = (try? store.generations()) ?? []
        let presentObjects = (try? store.objectIDs()) ?? []
        let presentBlobs = (try? store.blobIDs()) ?? []
        var objectCache = [BackupManifest.RevisionEntry: Result<RevisionRecord, VaultError>]()
        var blobCache = [BlobRecord: Bool]()
        var results = [BackupVerification.Generation]()

        for generation in generationList {
            var problems = [String]()
            let manifest: BackupManifest
            do throws(VaultError) {
                manifest = try self.manifest(generation)
            } catch {
                results.append(.init(generation: generation, createdMs: nil, itemCount: 0, revisionCount: 0,
                                     problems: [error == .authenticationFailed
                                        ? "Can't be read with this Recovery Key. It was made before the key was replaced, or it is damaged."
                                        : "The list of contents can't be read: \(error.description)"]))
                continue
            }
            var revisions = [RevisionRecord]()
            for entry in manifest.revisions {
                guard presentObjects.contains(entry.objectID) else {
                    problems.append("Missing file \(entry.objectID.data.hexString).object")
                    continue
                }
                let outcome = objectCache[entry] ?? {
                    do throws(VaultError) { return .success(try object(entry)) } catch { return .failure(error) }
                }()
                objectCache[entry] = outcome
                switch outcome {
                case .success(let revision): revisions.append(revision)
                case .failure(let error): problems.append("File \(entry.objectID.data.hexString).object: \(error.description)")
                }
            }
            var blobs = [BlobRecord]()
            var revisionBlobs = [UUID: [UUID]]()
            do throws(VaultError) {
                blobs = try manifest.blobRecords()
                revisionBlobs = try Self.revisionBlobs(manifest, blobs: blobs)
            } catch {
                problems.append("The list of attachments can't be read: \(error.description)")
            }
            for blob in blobs {
                let name = "\(blob.id.data.hexString).blob"
                guard presentBlobs.contains(blob.id) else {
                    problems.append("Missing attachment file \(name)")
                    continue
                }
                let intact = blobCache[blob] ?? blobMatches(blob)
                blobCache[blob] = intact
                if !intact { problems.append("Attachment file \(name) is damaged") }
            }
            var itemCount = manifest.items.filter { !$0.deleted }.count
            if problems.isEmpty {
                let contents = BackupContents(header: header, generation: generation, createdMs: manifest.createdMs, masterKey: masterKey,
                                              spaceKeys: manifest.spaceKeys, items: manifest.items, revisions: revisions,
                                              blobs: blobs, revisionBlobs: revisionBlobs, store: store)
                do throws(VaultError) {
                    let items = try contents.currentItems()
                    itemCount = items.count
                    let listed = Set(blobs.map(\.id))
                    let missing = items.compactMap(\.note).flatMap(\.blobIDs).filter { !listed.contains($0) }
                    if !missing.isEmpty {
                        problems.append("\(missing.count) attachment\(missing.count == 1 ? " is" : "s are") missing from this backup")
                    }
                } catch {
                    problems.append("Notes can't be decrypted: \(error.description)")
                }
            }
            results.append(.init(generation: generation, createdMs: manifest.createdMs, itemCount: itemCount,
                                 revisionCount: manifest.revisions.count, problems: problems))
        }
        return BackupVerification(generations: results)
    }

    /// Reads an attachment file in pieces (downloading it if it was evicted)
    /// and checks its size and hash.
    private func blobMatches(_ blob: BlobRecord) -> Bool {
        guard let source = try? store.openBlob(blob.id) else { return false }
        defer { source.close() }
        let hasher = Blake2bHasher()
        var count: Int64 = 0
        while let piece = try? source.read(1 << 20), !piece.isEmpty {
            hasher.update(piece)
            count += Int64(piece.count)
        }
        return count == blob.byteCount && hasher.finish() == blob.hash
    }

    private func manifest(_ generation: UInt64) throws(VaultError) -> BackupManifest {
        try BackupManifest.open(try store.readManifest(generation), backupKey: backupKey, vaultID: header.vaultID, generation: generation)
    }

    private func object(_ entry: BackupManifest.RevisionEntry) throws(VaultError) -> RevisionRecord {
        let sealed = try store.readObject(entry.objectID)
        guard Sodium.blake2b256(sealed).hexString == entry.objectHash else { throw .corrupted("hash mismatch") }
        let revision = try BackupObject.open(sealed, objectID: entry.objectID, backupKey: backupKey, vaultID: header.vaultID)
        guard revision.revisionID == entry.revisionID else { throw .corrupted("object holds the wrong revision") }
        return revision
    }
}
