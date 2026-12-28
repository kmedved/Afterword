// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public struct BackupResult: Equatable, Sendable {
    public let generation: UInt64
    public let createdMs: UInt64
    public let itemCount: Int
    public let objectsWritten: Int
    public let objectsReused: Int
    public let manifestsRemoved: Int
    public let objectsRemoved: Int
    public var blobsWritten = 0
    public var blobsRemoved = 0
}

public enum BackupWriter {
    public static let defaultRetainedGenerations = 10
    /// Unreferenced objects younger than this are left alone by garbage collection.
    public static let orphanGracePeriod: TimeInterval = 24 * 60 * 60

    /// Writes a new generation into a backup folder, reusing objects that
    /// earlier generations already stored. Keeps the newest
    /// `retainGenerations` manifests and deletes objects none of them reference.
    ///
    /// With `coordinated: true` the whole run happens inside one
    /// `NSFileCoordinator` write, which iCloud Drive and other file providers expect.
    public static func write(
        _ snapshot: BackupSnapshot,
        toDirectory root: URL,
        retainGenerations: Int = defaultRetainedGenerations,
        coordinated: Bool = false,
        nowMs: UInt64 = HybridLogicalClock.currentMilliseconds()
    ) throws(VaultError) -> BackupResult {
        guard retainGenerations >= 1 else { throw .invalidArgument("must retain at least one generation") }
        guard coordinated else {
            return try writeUncoordinated(snapshot, root: root, retain: retainGenerations, nowMs: nowMs)
        }
        // If iCloud Drive evicted the header, download it first with a
        // coordinated read, outside the folder-wide write below (nesting the
        // two could deadlock).
        let headerURL = DirectoryBackupStore(root: root).headerURL
        if FileManager.default.fileExists(atPath: DirectoryBackupStore.placeholderURL(for: headerURL).path) {
            _ = try coordinatedRead(headerURL)
        }
        var outcome: Result<BackupResult, VaultError> = .failure(.io("file coordination did not run"))
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: root, options: .forMerging, error: &coordinationError) { url in
            do throws(VaultError) {
                outcome = .success(try writeUncoordinated(snapshot, root: url, retain: retainGenerations, nowMs: nowMs))
            } catch {
                outcome = .failure(error)
            }
        }
        if let coordinationError { throw .io("file coordination failed: \(coordinationError.localizedDescription)") }
        return try outcome.get()
    }

    private static func writeUncoordinated(
        _ snapshot: BackupSnapshot,
        root: URL,
        retain: Int,
        nowMs: UInt64
    ) throws(VaultError) -> BackupResult {
        let store = DirectoryBackupStore(root: root)
        let vaultID = snapshot.vaultID
        let key = snapshot.backupKey

        // Never mix two vaults in one folder.
        let existingHeader = try store.readHeader()
        if let existingHeader, existingHeader.vaultID != vaultID { throw .vaultMismatch }
        try store.prepareDirectories()
        if existingHeader != snapshot.header {
            try store.writeHeader(snapshot.header)
        }

        let generations = try store.generations()
        let existingObjects = try store.objectIDs()

        // Reuse objects from the newest manifest that still opens.
        var reusable = [UUID: BackupManifest.RevisionEntry]()
        var listedBlobs = [UUID: BlobRecord]()
        for generation in generations.reversed() {
            guard let data = try? store.readManifest(generation),
                  let manifest = try? BackupManifest.open(data, backupKey: key, vaultID: vaultID, generation: generation) else { continue }
            for entry in manifest.revisions where existingObjects.contains(entry.objectID) {
                reusable[entry.revisionID] = entry
            }
            for record in (try? manifest.blobRecords()) ?? [] { listedBlobs[record.id] = record }
            break
        }

        var entries = [BackupManifest.RevisionEntry]()
        var written = 0
        for revision in snapshot.revisions {
            // Reuse an existing object only if it is still intact, so one
            // damaged file can't carry over into every later generation.
            let blobIDs = snapshot.revisionBlobs[revision.revisionID]
            if let entry = reusable[revision.revisionID],
               let existing = try? store.readObject(entry.objectID),
               Sodium.blake2b256(existing).hexString == entry.objectHash {
                entries.append(.init(revisionID: entry.revisionID, objectID: entry.objectID, objectHash: entry.objectHash, blobIDs: blobIDs))
                continue
            }
            let objectID = UUID()
            let sealed = try BackupObject.seal(revision, objectID: objectID, backupKey: key, vaultID: vaultID)
            try store.writeObject(objectID, sealed)
            entries.append(.init(revisionID: revision.revisionID, objectID: objectID, objectHash: Sodium.blake2b256(sealed).hexString,
                                 blobIDs: blobIDs))
            written += 1
        }

        // Attachment files, copied verbatim (they're already encrypted, and
        // their keys are only inside the revisions). An intact copy is
        // reused. A copy iCloud Drive evicted is reused without downloading
        // it if the newest manifest lists the same file; Verify Backup
        // downloads and checks it. Anything else is copied again.
        var blobsWritten = 0
        for blob in snapshot.blobs {
            let destination = store.blobURL(blob.id)
            if FileManager.default.fileExists(atPath: destination.path) {
                if BlobFiles.matches(destination, blob) { continue }
            } else if store.isBlobEvicted(blob.id) {
                if listedBlobs[blob.id] == blob { continue }
                try? FileManager.default.removeItem(at: DirectoryBackupStore.placeholderURL(for: destination))
            }
            let source = BlobFiles.url(blob.id, in: snapshot.blobsDirectory.deletingLastPathComponent())
            do {
                try BlobFiles.copyVerified(blob, to: destination, protected: false) { write in try BlobFiles.stream(source, write) }
            } catch {
                throw (error as? VaultError) ?? .io("could not back up an attachment: \(error.localizedDescription)")
            }
            blobsWritten += 1
        }

        // The manifest goes last: until it exists, the new objects are
        // unreferenced. If another device took the generation number first,
        // use the next one rather than overwrite its manifest.
        var generation = (generations.last ?? 0) + 1
        while true {
            let manifest = BackupManifest(
                version: BackupManifest.currentVersion, generation: generation, createdMs: nowMs, deviceID: snapshot.deviceID,
                spaceKeys: snapshot.spaceKeys, items: snapshot.items, revisions: entries,
                blobs: snapshot.blobs.map(BackupManifest.BlobEntry.init)
            )
            if try store.writeManifestIfAbsent(generation, try manifest.sealed(backupKey: key, vaultID: vaultID)) { break }
            generation += 1
        }

        // Retention: keep the newest `retain` manifests.
        let allGenerations = try store.generations()
        let expired = allGenerations.dropLast(retain)
        for old in expired { try store.deleteManifest(old) }

        // Garbage-collect objects only if every retained manifest opens, so a
        // damaged manifest never causes its objects to be deleted.
        var referenced = Set(entries.map(\.objectID))
        var referencedBlobs = snapshot.blobIDs
        var allOpened = true
        for retained in allGenerations.suffix(retain) where retained != generation {
            guard let data = try? store.readManifest(retained),
                  let old = try? BackupManifest.open(data, backupKey: key, vaultID: vaultID, generation: retained) else {
                allOpened = false
                break
            }
            referenced.formUnion(old.revisions.map(\.objectID))
            referencedBlobs.formUnion((old.blobs ?? []).map(\.blobID))
        }
        // Objects written in the last day are never collected: they may belong
        // to a backup another device is writing to this folder right now.
        var removed = 0
        if allOpened {
            let graceCutoff = Date(timeIntervalSince1970: Double(nowMs) / 1000 - orphanGracePeriod)
            for orphan in try store.objectIDs().subtracting(referenced) {
                guard let modified = store.objectModificationDate(orphan), modified <= graceCutoff else { continue }
                try store.deleteObject(orphan)
                removed += 1
            }
        }
        var blobsRemoved = 0
        if allOpened {
            let graceCutoff = Date(timeIntervalSince1970: Double(nowMs) / 1000 - orphanGracePeriod)
            for orphan in try store.blobIDs().subtracting(referencedBlobs) {
                guard let modified = store.blobModificationDate(orphan), modified <= graceCutoff else { continue }
                try store.deleteBlob(orphan)
                blobsRemoved += 1
            }
        }

        var result = BackupResult(generation: generation, createdMs: nowMs, itemCount: snapshot.itemCount,
                                  objectsWritten: written, objectsReused: entries.count - written,
                                  manifestsRemoved: expired.count, objectsRemoved: removed)
        result.blobsWritten = blobsWritten
        result.blobsRemoved = blobsRemoved
        return result
    }

    /// Builds a single-file encrypted archive (one generation, all
    /// committed revisions and their attachment files), handing it to `sink`
    /// piece by piece. Attachment files are streamed from the vault and
    /// checked against their recorded hash on the way.
    public static func writeArchive(_ snapshot: BackupSnapshot, nowMs: UInt64 = HybridLogicalClock.currentMilliseconds(),
                                    to sink: (Data) throws -> Void) throws {
        var objects = [(UUID, Data)]()
        var entries = [BackupManifest.RevisionEntry]()
        for revision in snapshot.revisions {
            let objectID = UUID()
            let sealed = try BackupObject.seal(revision, objectID: objectID, backupKey: snapshot.backupKey, vaultID: snapshot.vaultID)
            objects.append((objectID, sealed))
            entries.append(.init(revisionID: revision.revisionID, objectID: objectID, objectHash: Sodium.blake2b256(sealed).hexString,
                                 blobIDs: snapshot.revisionBlobs[revision.revisionID]))
        }
        let manifest = BackupManifest(
            version: BackupManifest.currentVersion, generation: 1, createdMs: nowMs, deviceID: snapshot.deviceID,
            spaceKeys: snapshot.spaceKeys, items: snapshot.items, revisions: entries,
            blobs: snapshot.blobs.map(BackupManifest.BlobEntry.init)
        )
        let sealedManifest = try manifest.sealed(backupKey: snapshot.backupKey, vaultID: snapshot.vaultID)
        let vaultDirectory = snapshot.blobsDirectory.deletingLastPathComponent()
        try ArchiveBackupStore.write(header: snapshot.header, generation: 1, manifest: sealedManifest, objects: objects,
                                     blobs: snapshot.blobs, blobBytes: { blob, write in
            let hasher = Blake2bHasher()
            var count: Int64 = 0
            try BlobFiles.stream(BlobFiles.url(blob.id, in: vaultDirectory)) { piece in
                hasher.update(piece)
                count += Int64(piece.count)
                guard count <= blob.byteCount else { throw VaultError.corrupted("attachment \(blob.id) is too long") }
                try write(piece)
            }
            guard count == blob.byteCount, hasher.finish() == blob.hash else {
                throw VaultError.corrupted("attachment \(blob.id) doesn't match its hash")
            }
        }, to: sink)
    }

    /// Writes an archive into a new file at `url` (refusing to replace one).
    /// A partial file is deleted if anything fails.
    public static func writeArchive(_ snapshot: BackupSnapshot, toFile url: URL,
                                    nowMs: UInt64 = HybridLogicalClock.currentMilliseconds()) throws {
        // Refuses atomically if the name is taken; only a file made here is
        // ever deleted.
        let handle = try BlobFiles.createExclusively(at: url)
        do {
            defer { try? handle.close() }
            try writeArchive(snapshot, nowMs: nowMs) { try handle.write(contentsOf: $0) }
            try handle.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// The whole archive in memory (tests and fixtures; the app streams to a file).
    public static func archive(_ snapshot: BackupSnapshot, nowMs: UInt64 = HybridLogicalClock.currentMilliseconds()) throws -> Data {
        var out = Data()
        try writeArchive(snapshot, nowMs: nowMs) { out.append($0) }
        return out
    }
}
