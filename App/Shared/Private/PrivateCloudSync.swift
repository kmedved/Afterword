#if os(iOS) || os(macOS)
import AfterwordCore
import CloudKit
import Foundation

// The Private section's half of `AfterwordCloudSync`. Everything it sends and receives is sealed, so it goes on while the
// section is locked. As with notes, what still has to be sent is never saved: it is what differs between a file and the
// copy of it iCloud last held.

/// What the change-tag cache keeps of an item: which state of it iCloud has, and a note's or topic's sealed file, which
/// two devices' changes are merged from.
struct ExchangedPrivateItem: Codable {
    let digest: String
    let main: Data?
    /// Nil from an Afterword that didn't know of a note's earlier versions, and so didn't keep them.
    let hasVersions: Bool?
}

/// Something that has been in the Private section's Recently Deleted for 30 days. It is deleted here once iCloud has its
/// tombstone, and only while it is as it was (`digest`), so one restored on another device meanwhile is kept.
struct ExpiredPrivateItem {
    let digest: String
    let tombstone: PrivateContent
}

enum PrivateSyncError: Error {
    /// Only the key can bring the two changes together.
    case locked
}

// MARK: - Records

extension CloudKitSchema {
    /// The fields that hold files.
    static let assetKeys = ["file", "history", "mainFile", "textFile", "historyFile"]

    /// Deletes the copies `fetchRecords(copyingAssets:)` made.
    static func removeFiles(of record: CKRecord) {
        for key in assetKeys {
            if let copy = (record[key] as? CKAsset)?.fileURL { try? FileManager.default.removeItem(at: copy) }
        }
    }

    /// A record holds 1 MB in its fields. Longer parts travel as files.
    private static let inlineLimit = 300_000

    static func makePrivateRecord(
        _ content: PrivateContent, isDeleted: Bool, of item: PrivateItem, existing: CKRecord?, staging: (String) -> URL
    ) throws -> CKRecord {
        let kind = RecordKind.privateItem(item)
        let record = existing ?? CKRecord(recordType: kind.recordType, recordID: kind.recordID)
        record["digest"] = content.digest
        record["isDeleted"] = isDeleted ? 1 : 0
        // Both forms of a part are always written, so none is left over from before.
        for (key, part) in [("main", content.main), ("text", content.text ?? Data()), ("history", content.history ?? Data())] {
            // They are never taken away from a note. This device doesn't have them yet.
            if key == "history", content.history == nil, !isDeleted { continue }
            let isInline = part.count <= inlineLimit
            record[key] = isInline ? part : Data()
            if isInline {
                record["\(key)File"] = nil
            } else {
                try part.write(to: staging(key), options: .atomic)
                record["\(key)File"] = CKAsset(fileURL: staging(key))
            }
        }
        return record
    }

    static func decodePrivateContent(from record: CKRecord) throws -> PrivateContent {
        func part(_ key: String) throws -> Data? {
            if let inline = record[key] as? Data, !inline.isEmpty { return inline }
            guard let file = (record["\(key)File"] as? CKAsset)?.fileURL else { return nil }
            return try Data(contentsOf: file)
        }
        guard let main = try part("main") else { throw SchemaError.invalidRecord(record.recordID.recordName) }
        let content = PrivateContent(main: main, text: try part("text"), history: try part("history"))
        guard content.digest == record["digest"] as? String else { throw SchemaError.invalidRecord(record.recordID.recordName) }
        return content
    }

    static func exchangedPrivateItem(from record: CKRecord, _ item: PrivateItem) throws -> ExchangedPrivateItem {
        guard let digest = record["digest"] as? String else { throw SchemaError.invalidRecord(record.recordID.recordName) }
        let isMergedFromBase = switch item {
        case .note, .topic: true
        default: false
        }
        return ExchangedPrivateItem(digest: digest, main: isMergedFromBase ? record["main"] as? Data : nil, hasVersions: true)
    }
}

// MARK: - For a library

/// What a library asks of iCloud. The open library asks `AfterwordCloudSync` itself, the Private section by way of
/// `PrivateLibrarySync`.
protocol LibrarySync: Sendable {
    /// Recordings being deleted for good, already gone for the user.
    func pendingPurgeIDs() async -> Set<UUID>
    func markManifestsUpdated(ids: [UUID]) async
    func recordTranscriptCreated(recordingID: UUID, engineID: String) async
    /// Saves a summary here too.
    func saveSummary(_ summary: RecordingSummary) async throws
    func downloadAudioOnDemand(recordingID: UUID) async throws -> StoredRecording
    func requestPermanentPurge(recordingID: UUID, isAutoExpiry: Bool, syncImmediately: Bool) async -> Bool
    @discardableResult func syncNow(userInitiated: Bool) async -> Bool
}

extension AfterwordCloudSync: LibrarySync {}

struct PrivateLibrarySync: LibrarySync {
    /// Nil in the demo, which has no iCloud.
    let cloud: AfterwordCloudSync?
    let stores: PrivateStores

    func pendingPurgeIDs() -> Set<UUID> { [] }

    func markManifestsUpdated(ids: [UUID]) async { await cloud?.markPrivateChanged(ids.map { .recording($0) }) }

    func recordTranscriptCreated(recordingID: UUID, engineID: String) async {
        await cloud?.markPrivateChanged([.transcript(recordingID, engineKey: RecordingStoreLayout.sanitizeEngineKey(engineID))])
    }

    func saveSummary(_ summary: RecordingSummary) async throws {
        try await stores.recordings.saveSummary(summary)
        await cloud?.markPrivateChanged([.summary(summary.recordingId, summary.preset)])
    }

    func downloadAudioOnDemand(recordingID: UUID) async throws -> StoredRecording {
        try await cloud?.downloadPrivateAsset(.audio(recordingID))
        guard let recording = try await stores.recordings.loadRecording(id: recordingID), recording.hasLocalAudio else {
            throw RecordingRepositoryError.recordingNotFound(recordingID)
        }
        return recording
    }

    /// Everything of it goes here at once, and from iCloud after its tombstone is there. (What has expired in Recently
    /// Deleted goes by `expirePrivateItems`.)
    func requestPermanentPurge(recordingID: UUID, isAutoExpiry: Bool, syncImmediately: Bool) async -> Bool {
        guard (try? await stores.recordings.purgeToTombstone(id: recordingID)) != nil else { return false }
        await cloud?.markPrivateChanged([.recording(recordingID)])
        return true
    }

    func syncNow(userInitiated: Bool) async -> Bool { await cloud?.syncNow(userInitiated: userInitiated) ?? true }
}

// MARK: - From the app

extension AfterwordCloudSync {
    /// This device changed these items. `CKSyncEngine` sends them by itself in a moment. A note brings the files that were
    /// attached to it.
    func markPrivateChanged(_ items: some Sequence<PrivateItem> & Sendable) {
        for item in items {
            privateUploads.insert(item)
            guard case .note(let id) = item else { continue }
            // A file never changes: one that is there already stays as it is.
            privateUploads.formUnion(replica.items(ofNote: id).filter { $0.isAsset && !hasCachedServerRecord(.privateItem($0)) })
        }
        queueForAutomaticSync()
    }

    /// Deletes for good what has been in Recently Deleted for 30 days. Only right after a sync, like the open library's.
    func expirePrivateItems() async {
        guard let privateStores else { return }
        let recordings = (try? await privateStores.recordings.expiredTrashedRecordings()) ?? []
        let notes = ((try? privateStores.notes.listNotes(includeTrashed: true)) ?? []).filter(\.manifest.isExpired)
        // Sync may have brought it back since it was listed. What is read here is what decides, and what is deleted.
        func expire(_ item: PrivateItem, _ tombstone: (PrivateContent) throws -> (some Encodable)?) {
            guard let content = try? replica.content(of: item), let tombstone = try? tombstone(content),
                  let main = try? AfterwordJSONCoding.makeEncoder().encode(tombstone) else { return }
            expiredPrivateItems[item] = ExpiredPrivateItem(digest: content.digest, tombstone: PrivateContent(main: main))
            privateUploads.insert(item)
        }
        for id in recordings.map(\.id) {
            expire(.recording(id)) {
                let manifest = try privateStores.recording(id, in: $0)
                return Self.isExpiredInTrash(manifest) ? manifest.strippedTombstone(deletedAt: Date()) : nil
            }
        }
        for id in notes.map(\.id) {
            expire(.note(id)) {
                let manifest = try privateStores.note(id, in: $0)
                return manifest.isExpired ? manifest.strippedTombstone(deletedAt: Date()) : nil
            }
        }
        guard !expiredPrivateItems.isEmpty else { return }
        log.info("Deleting \(expiredPrivateItems.count) private item(s) that were in Recently Deleted for 30 days")
        await sendPending()
    }

    /// Downloads one private recording's audio or attached file, still sealed. Syncing an iPhone never does (Invariant 3).
    func downloadPrivateAsset(_ item: PrivateItem) async throws {
        guard replica.fileURL(of: item) == nil else { return }
        try requireNotPaused()
        let recordID = CloudKitSchema.RecordKind.privateItem(item).recordID
        guard let record = try await fetchRecords([recordID], quality: .userInitiated, copyingAssets: true).found[recordID] else {
            throw CloudKitSchema.SchemaError.missingAsset
        }
        defer { CloudKitSchema.removeFiles(of: record) }
        try storeAsset(of: record, item)
        // It is in iCloud, so it never goes back up from here.
        queueServerRecordCache(record)
        persistStateAndFlushServerRecords()
    }
}

// MARK: - From the sync engine

extension AfterwordCloudSync {
    /// Queues everything that differs from what iCloud last held.
    func reconcilePrivateItems() {
        for item in replica.items() {
            let kind = CloudKitSchema.RecordKind.privateItem(item)
            guard !item.isAsset || !isAwaitingUnlock(item) else { continue }
            let last = item.isAsset ? nil : cachedServerContent(ExchangedPrivateItem.self, of: kind)
            if case .note = item, let last, last.hasVersions == nil { requeueFetch(of: item) }
            let isInCloud = item.isAsset ? hasCachedServerRecord(kind) : (try? replica.content(of: item))?.digest == last?.digest
            if !isInCloud { privateUploads.insert(item) }
        }
    }

    /// The record to save for a queued item. Nil: nothing to save anymore.
    func outgoingPrivateRecord(_ item: PrivateItem) throws -> CKRecord? {
        guard privateUploads.contains(item) else { return nil }
        let kind = CloudKitSchema.RecordKind.privateItem(item)
        if item.isAsset {
            guard !replica.isDeleted(item), let file = replica.fileURL(of: item) else {
                privateUploads.remove(item)
                return nil
            }
            let record = CKRecord(recordType: kind.recordType, recordID: kind.recordID)
            record["ext"] = file.pathExtension
            record["file"] = CKAsset(fileURL: file)
            return record
        }
        guard var content = try replica.content(of: item) else {
            privateUploads.remove(item)
            return nil
        }
        var isDeleted = replica.isDeleted(item)
        if let expired = expiredPrivateItems[item] {
            if expired.digest == content.digest {
                (content, isDeleted) = (expired.tombstone, true)
            } else {
                expiredPrivateItems[item] = nil
            }
        }
        return try CloudKitSchema.makePrivateRecord(
            content, isDeleted: isDeleted, of: item, existing: loadCachedServerRecord(kind.recordID),
            staging: { outgoingFile($0, of: item) }
        )
    }

    /// iCloud has this record now. Something changed again since it was sent stays queued.
    func didSavePrivateRecord(_ record: CKRecord, _ item: PrivateItem) {
        log.info("CloudKit saved a private \(item.isAsset ? "file" : "item")")
        if item.isAsset {
            privateUploads.remove(item)
            deleteIfOrphaned(item)
            return
        }
        for key in ["main", "text", "history"] { try? FileManager.default.removeItem(at: outgoingFile(key, of: item)) }
        let digest = record["digest"] as? String
        if let expired = expiredPrivateItems[item], expired.tombstone.digest == digest {
            expiredPrivateItems[item] = nil
            hasUnpublishedPrivateChanges = true
            do {
                _ = try replica.store(expired.tombstone, as: item, lastExchanged: nil)
            } catch {
                // Nothing goes up over the tombstone before it is here too.
                requeueFetch(of: item)
                log.error("Couldn't delete the files of a private item; trying again: \(error)")
            }
        }
        if (try? replica.content(of: item))?.digest == digest { privateUploads.remove(item) }
        if record["isDeleted"] as? Int == 1 {
            deletePrivateChildren(of: item)
        } else if case .note(let id) = item, privateStores != nil {
            deleteRemovedPrivateAttachments(ofNote: id)
        }
    }

    func applyFetchedPrivateRecord(_ record: CKRecord, _ item: PrivateItem) async throws {
        hasUnpublishedPrivateChanges = true
        let kind = CloudKitSchema.RecordKind.privateItem(item)
        if item.isAsset {
            privateUploads.remove(item)
            if replica.isDeleted(item) {
                deleteIfOrphaned(item)
            } else if replica.fileURL(of: item) == nil {
                try storeAsset(of: record, item)
            }
            return
        }
        let remote = try CloudKitSchema.decodePrivateContent(from: record)
        let last = cachedServerContent(ExchangedPrivateItem.self, of: kind)
        switch try replica.store(remote, as: item, lastExchanged: last?.digest) {
        case .stored, .unchanged:
            break
        case .deletedHere:
            if case .note = item, remote.digest != last?.digest, !movesAway(of: kind).isEmpty {
                try replica.bringBack(remote, as: item)
                log.info("Kept a note that was moved out of Private: another device changed it before iCloud knew")
            } else {
                deleteIfOrphaned(item)
            }
        case .conflict:
            guard let privateStores else { throw PrivateSyncError.locked }
            if let copy = try await privateStores.merge(
                remote, as: item, base: last?.main, keptVersions: last?.hasVersions == true
            ) { privateUploads.insert(copy) }
            log.info("Merged a private item that was changed on two devices")
        }
        if let here = try replica.content(of: item), here.digest != remote.digest {
            privateUploads.insert(item)
        } else {
            privateUploads.remove(item)
        }
        // The device that deleted it may have stopped before it got to its files.
        if replica.isDeleted(item), role == .mac, record["isDeleted"] as? Int == 1 { deletePrivateChildren(of: item) }
    }

    /// The record is gone from iCloud, which Afterword only ever does to what belonged to something deleted.
    func didFindPrivateRecordDeleted(_ item: PrivateItem) {
        hasUnpublishedPrivateChanges = true
        switch item {
        case .recording, .note, .topic:
            // Deleted by hand in CloudKit. Kept as a deletion, and sent back as one, so no device brings it back.
            do { try replica.deleteForGood(item) } catch { log.error("Couldn't delete a private item: \(error)") }
            privateUploads.insert(item)
        case .transcript, .summary, .audio, .attachment:
            guard !replica.isDeleted(item), replica.fileURL(of: item) != nil else { return }
            if case .attachment = item, privateStores == nil {
                // Most likely it was taken off its note, which only the key can tell (`settleAwaitedAttachments`).
                privateUploads.remove(item)
                awaitUnlock(item)
            } else {
                privateUploads.insert(item)
                deleteRemovedPrivateAttachments()
            }
        }
    }

    /// Unlocked: files that are gone from iCloud and are still on their notes go up again. The others were deleted here
    /// just now (`deleteRemovedPrivateAttachments`).
    func settleAwaitedAttachments(_ items: [PrivateItem]) {
        for item in items where !hasCachedServerRecord(.privateItem(item)) && !replica.isDeleted(item) && replica.fileURL(of: item) != nil {
            privateUploads.insert(item)
        }
    }

    /// Takes the files of attachments that were taken off their notes out of iCloud, once it has the notes without them.
    /// Which those are only the key tells.
    func deleteRemovedPrivateAttachments(ofNote only: UUID? = nil) {
        guard let removed = try? privateStores?.removedAttachments() else { return }
        for item in removed {
            guard case .attachment(_, let note) = item, only == nil || only == note, !privateUploads.contains(.note(note)),
                  // An iPhone knows nothing of the files it never had, and asks for the ones it just took off.
                  only != nil || hasCachedServerRecord(.privateItem(item)) else { continue }
            guard sentPrivateDeletes.insert(item).inserted else { continue }
            enqueueStrayDelete(CloudKitSchema.RecordKind.privateItem(item).recordID)
        }
    }

    static func needsUnlock(_ error: Error) -> Bool {
        if case SealedFileError.missingKey = error { return true }
        return error is PrivateSyncError
    }

    private func storeAsset(of record: CKRecord, _ item: PrivateItem) throws {
        guard let file = (record["file"] as? CKAsset)?.fileURL else { throw CloudKitSchema.SchemaError.missingAsset }
        try replica.storeAsset(from: file, as: item, fileExtension: record["ext"] as? String ?? "")
    }

    /// Takes everything that belonged to a deleted recording or note out of iCloud, where its deletion now is.
    private func deletePrivateChildren(of item: PrivateItem) {
        var children = (cachedServerRecordNames(in: .privateItems) + cachedServerRecordNames(in: .privateAssets))
            .compactMap(PrivateItem.init(name:)).filter { $0 != item && $0.owner == item }
        switch item {
        case .recording(let id): children += [.audio(id)] + SummaryPreset.allCases.map { .summary(id, $0) }
        case .note(let id): children += replica.deletedAttachments(ofNote: id).map { .attachment($0, of: id) }
        case .topic, .transcript, .summary, .audio, .attachment: break
        }
        for child in Set(children) { enqueueStrayDelete(CloudKitSchema.RecordKind.privateItem(child).recordID) }
    }

    /// Something that belongs to a deleted recording or note goes from iCloud too, but only once the deletion is there.
    private func deleteIfOrphaned(_ item: PrivateItem) {
        let owner = item.owner
        guard owner != item, replica.isDeleted(owner), let deletion = try? replica.content(of: owner),
              deletion.digest == cachedServerContent(ExchangedPrivateItem.self, of: .privateItem(owner))?.digest else { return }
        enqueueStrayDelete(CloudKitSchema.RecordKind.privateItem(item).recordID)
    }

    private func outgoingFile(_ part: String, of item: PrivateItem) -> URL {
        stagingDir.appendingPathComponent("upload-private-\(item.name)-\(part)")
    }
}
#endif
