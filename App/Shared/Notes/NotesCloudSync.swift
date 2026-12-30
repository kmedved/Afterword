#if os(iOS) || os(macOS)
import AfterwordCore
import CloudKit
import Foundation

// The notes half of `AfterwordCloudSync`. What still has to be sent is never saved: it is what differs between a note's
// file and the copy of it iCloud last held, which the change-tag cache keeps (`cachedServerContent`).

/// The notes, topics and attached files this launch has found to differ from iCloud.
struct NoteUploads {
    var notes: Set<UUID> = []
    var topics: Set<UUID> = []
    /// Attached files iCloud doesn't have, and the note each is on.
    var attachments: [UUID: UUID] = [:]
    /// Notes whose 30 days in Recently Deleted are over. They are deleted here once iCloud has the deletion, so one
    /// restored on another device meanwhile is kept.
    var expired: Set<UUID> = []
}

// MARK: - Records

extension CloudKitSchema {
    /// A note's text travels as a file, like a transcript's: a long one doesn't fit in a record's fields. So do its earlier
    /// versions (`NoteRepository.history`).
    static func makeNoteRecord(_ note: StoredNote, history: Data?, textFile: URL, historyFile: URL, existing: CKRecord?) throws -> CKRecord {
        let kind = RecordKind.notes(.note(note.id))
        let record = existing ?? CKRecord(recordType: kind.recordType, recordID: kind.recordID)
        record["manifestJSON"] = try json(note.manifest)
        record["modifiedAt"] = note.modifiedAt
        record["deletedAt"] = note.manifest.deletedAt
        if note.manifest.isTombstoned {
            record["file"] = nil
            record["history"] = nil
        } else {
            try gzip(Data(note.text.utf8)).write(to: textFile, options: .atomic)
            record["file"] = CKAsset(fileURL: textFile)
            if let history {
                try gzip(history).write(to: historyFile, options: .atomic)
                record["history"] = CKAsset(fileURL: historyFile)
            }
        }
        return record
    }

    static func decodeNoteManifest(from record: CKRecord) throws -> NoteManifest {
        let manifest = try decode(NoteManifest.self, from: record, "manifestJSON")
        guard record.recordID == RecordKind.notes(.note(manifest.id)).recordID,
              manifest.schemaVersion <= NoteManifest.currentSchemaVersion else {
            throw SchemaError.invalidRecord(record.recordID.recordName)
        }
        return manifest
    }

    static func decodeNoteText(from record: CKRecord) throws -> String {
        guard let file = (record["file"] as? CKAsset)?.fileURL else { throw SchemaError.missingAsset }
        guard let text = String(data: try gunzip(Data(contentsOf: file)), encoding: .utf8) else {
            throw SchemaError.invalidRecord(record.recordID.recordName)
        }
        return text
    }

    /// Its earlier versions. A record from an Afterword that knew of none has none.
    static func decodeNoteVersions(from record: CKRecord) throws -> [NoteVersion] {
        guard let file = (record["history"] as? CKAsset)?.fileURL else { return [] }
        return try NoteRepository.versions(in: gunzip(Data(contentsOf: file)))
    }

    static func makeTopicRecord(_ topic: NoteTopic, existing: CKRecord?) throws -> CKRecord {
        let kind = RecordKind.notes(.topic(topic.id))
        let record = existing ?? CKRecord(recordType: kind.recordType, recordID: kind.recordID)
        record["topicJSON"] = try json(topic)
        record["modifiedAt"] = topic.modifiedAt
        record["deletedAt"] = topic.deletedAt
        return record
    }

    static func decodeTopic(from record: CKRecord) throws -> NoteTopic {
        let topic = try decode(NoteTopic.self, from: record, "topicJSON")
        guard record.recordID == RecordKind.notes(.topic(topic.id)).recordID,
              topic.schemaVersion <= NoteTopic.currentSchemaVersion else {
            throw SchemaError.invalidRecord(record.recordID.recordName)
        }
        return topic
    }

    static func makeAttachmentRecord(_ attachment: NoteAttachment, of noteID: UUID, file: URL) -> CKRecord {
        let kind = RecordKind.notes(.attachment(attachment.id))
        let record = CKRecord(recordType: kind.recordType, recordID: kind.recordID)
        record["noteID"] = noteID.uuidString
        record["sha256"] = attachment.sha256
        record["file"] = CKAsset(fileURL: file)
        return record
    }

    private static func json(_ value: some Encodable) throws -> String {
        String(decoding: try AfterwordJSONCoding.makeEncoder().encode(value), as: UTF8.self)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from record: CKRecord, _ key: String) throws -> T {
        guard let json = record[key] as? String else { throw SchemaError.invalidRecord(record.recordID.recordName) }
        return try AfterwordJSONCoding.makeDecoder().decode(type, from: Data(json.utf8))
    }
}

// MARK: - From the app

extension AfterwordCloudSync {
    /// This device changed these notes and topics. `CKSyncEngine` sends them by itself in a moment, so typing doesn't
    /// start a sync with every save.
    func markNotesChanged(_ noteIDs: Set<UUID>, topics topicIDs: Set<UUID> = []) {
        noteUploads.notes.formUnion(noteIDs)
        noteUploads.topics.formUnion(topicIDs)
        for id in noteIDs {
            if let note = try? notes.loadNote(id) { queueAttachments(of: note) }
        }
        queueForAutomaticSync()
    }

    /// Another program changed the notes' files: finds what is different, and sends it.
    func reconcileNotesChangedOutside() {
        reconcileNotes()
        queueForAutomaticSync()
    }

    /// Deletes for good what has been in Recently Deleted for 30 days. Only right after a sync, like recordings.
    func expireTrashedNotes() async {
        let expired = ((try? notes.listNotes(includeTrashed: true)) ?? []).filter(\.manifest.isExpired).map(\.id)
        guard !expired.isEmpty else { return }
        log.info("Deleting \(expired.count) note(s) that were in Recently Deleted for 30 days")
        noteUploads.expired.formUnion(expired)
        noteUploads.notes.formUnion(expired)
        await sendPending()
    }

    /// Downloads one attached file. Syncing an iPhone never does (Invariant 3); opening the attachment does.
    func downloadNoteAttachment(_ id: UUID, of noteID: UUID) async throws -> StoredNote {
        guard let note = try notes.loadNote(noteID) else { throw NoteRepositoryError.noteNotFound(noteID) }
        if note.localAttachmentIDs.contains(id) { return note }
        try requireNotPaused()
        let recordID = CloudKitSchema.RecordKind.notes(.attachment(id)).recordID
        let answer = try await fetchRecords([recordID], quality: .userInitiated, copyingAssets: true)
        guard let record = answer.found[recordID], let copy = (record["file"] as? CKAsset)?.fileURL else {
            throw CloudKitSchema.SchemaError.missingAsset
        }
        defer { try? FileManager.default.removeItem(at: copy) }
        let stored = try notes.storeAttachment(id, of: noteID, from: copy)
        // It is in iCloud, so it never goes back up from here.
        queueServerRecordCache(record)
        persistStateAndFlushServerRecords()
        onNotesChanged?()
        return stored
    }
}

// MARK: - From the sync engine

extension AfterwordCloudSync {
    /// Queues everything that differs from what iCloud last held: edits from before a crash, or made outside the app.
    func reconcileNotes() {
        for note in (try? notes.listNotes(includeTrashed: true, includeTombstones: true)) ?? [] {
            let server = cachedServerContent(NoteManifest.self, of: .notes(.note(note.id)))
            // A deletion that was interrupted is finished here too.
            if note.manifest.isTombstoned { _ = try? notes.purge(note.id) }
            if server?.isTombstoned == true, !note.manifest.isTombstoned {
                purgeNote(note.id)
            } else {
                if note.manifest != server { noteUploads.notes.insert(note.id) }
                queueAttachments(of: note)
            }
        }
        for topic in (try? notes.listTopics(includeTombstones: true)) ?? []
        where topic != cachedServerContent(NoteTopic.self, of: .notes(.topic(topic.id))) {
            noteUploads.topics.insert(topic.id)
        }
    }

    private func queueAttachments(of note: StoredNote) {
        for id in note.localAttachmentIDs where !hasCachedServerRecord(.notes(.attachment(id))) {
            noteUploads.attachments[id] = note.id
        }
    }

    /// What can be sent now. A file waits until iCloud has its note as it is here.
    func noteChangesToSend() -> [CKRecord.ID] {
        noteUploads.notes.map { CloudKitSchema.RecordKind.notes(.note($0)).recordID }
            + noteUploads.topics.map { CloudKitSchema.RecordKind.notes(.topic($0)).recordID }
            + noteUploads.attachments.filter { !noteUploads.notes.contains($0.value) && hasCachedServerRecord(.notes(.note($0.value))) }
            .map { CloudKitSchema.RecordKind.notes(.attachment($0.key)).recordID }
    }

    /// The record to save for a queued note, topic or attachment. Nil: nothing to save anymore.
    func outgoingNoteRecord(_ kind: CloudKitSchema.NoteRecord) throws -> CKRecord? {
        let existing = { self.loadCachedServerRecord(CloudKitSchema.RecordKind.notes(kind).recordID) }
        switch kind {
        case .note(let id):
            guard noteUploads.notes.contains(id), var note = try notes.loadNote(id) else {
                noteUploads.notes.remove(id)
                return nil
            }
            if !note.manifest.isTombstoned, cachedServerContent(NoteManifest.self, of: .notes(kind))?.isTombstoned == true {
                // Deleted for good on the server; only the files here don't say so yet (Invariant 4).
                purgeNote(id)
                return nil
            }
            if noteUploads.expired.contains(id) {
                if note.manifest.isExpired {
                    note = StoredNote(manifest: note.manifest.strippedTombstone(deletedAt: Date()), text: "")
                } else {
                    noteUploads.expired.remove(id)
                }
            }
            return try CloudKitSchema.makeNoteRecord(
                note, history: notes.history(of: id), textFile: outgoingTextURL(of: id), historyFile: outgoingHistoryURL(of: id),
                existing: existing()
            )
        case .topic(let id):
            guard noteUploads.topics.contains(id), let topic = try notes.loadTopic(id) else {
                noteUploads.topics.remove(id)
                return nil
            }
            return try CloudKitSchema.makeTopicRecord(topic, existing: existing())
        case .attachment(let id):
            guard let noteID = noteUploads.attachments[id], let note = try notes.loadNote(noteID),
                  let attachment = note.attachments.first(where: { $0.id == id }), note.localAttachmentIDs.contains(id) else {
                noteUploads.attachments[id] = nil
                return nil
            }
            return CloudKitSchema.makeAttachmentRecord(attachment, of: noteID, file: notes.layout.attachmentURL(attachment, of: noteID))
        }
    }

    /// iCloud has this record now. Something changed again since it was sent stays queued.
    func didSaveNoteRecord(_ record: CKRecord, _ kind: CloudKitSchema.NoteRecord) {
        switch kind {
        case .note(let id):
            guard let saved = try? CloudKitSchema.decodeNoteManifest(from: record) else { return }
            deleteRemovedAttachments(of: saved)
            if saved.isTombstoned { purgeNote(id) }
            if let note = try? notes.loadNote(id), note.manifest != saved, !saved.isTombstoned { return }
            noteUploads.notes.remove(id)
            removeOutgoingText(of: id)
            log.info("CloudKit saved Note \(id)")
        case .topic(let id):
            if let saved = try? CloudKitSchema.decodeTopic(from: record), (try? notes.loadTopic(id)) == saved {
                noteUploads.topics.remove(id)
            }
        case .attachment(let id):
            let noteID = noteUploads.attachments.removeValue(forKey: id)
            // Taken off its note while it was uploading.
            if let noteID { deleteAttachmentIfRemoved(id, from: noteID) }
            log.info("CloudKit saved NoteAttachment \(id)")
        }
    }

    /// Applies a fetched note, topic or attachment.
    func applyFetchedNoteRecord(_ record: CKRecord, _ kind: CloudKitSchema.NoteRecord) throws {
        switch kind {
        case .note(let id):
            let remote = try CloudKitSchema.decodeNoteManifest(from: record)
            let text = remote.isTombstoned ? "" : try CloudKitSchema.decodeNoteText(from: record)
            let versions = remote.isTombstoned ? [] : try CloudKitSchema.decodeNoteVersions(from: record)
            let base = cachedServerContent(NoteManifest.self, of: .notes(kind))
            if !movesAway(of: .notes(kind)).isEmpty, try notes.bringBack(remote, text: text, versions: versions, base: base) != nil {
                log.info("Kept Note \(id), which was moved into Private: another device changed it before iCloud knew")
            }
            let outcome = try notes.merge(remote: remote, text: text, versions: versions, base: base)
            if outcome.needsUpload { noteUploads.notes.insert(id) } else { noteUploads.notes.remove(id) }
            if let copy = outcome.conflictCopy {
                noteUploads.notes.insert(copy.id)
                log.info("Kept both texts of Note \(id): it was changed on two devices")
            }
            queueAttachments(of: outcome.note)
            // The device that deleted them may have stopped before it got to this.
            if role == .mac { deleteRemovedAttachments(of: remote) }
        case .topic(let id):
            let outcome = try notes.merge(
                remote: CloudKitSchema.decodeTopic(from: record), base: cachedServerContent(NoteTopic.self, of: .notes(kind))
            )
            if outcome.needsUpload { noteUploads.topics.insert(id) } else { noteUploads.topics.remove(id) }
        case .attachment(let id):
            guard let noteID = (record["noteID"] as? String).flatMap(UUID.init(uuidString:)),
                  let file = (record["file"] as? CKAsset)?.fileURL else { throw CloudKitSchema.SchemaError.missingAsset }
            // Its note comes in the other zone. Until it is here this is asked for again (`handleAcceptFailure`).
            guard let note = try notes.loadNote(noteID) else { throw NoteRepositoryError.noteNotFound(noteID) }
            noteUploads.attachments[id] = nil
            if note.manifest.isTombstoned || note.manifest.removedAttachmentIDs.contains(id) {
                deleteAttachmentIfRemoved(id, from: noteID)
            } else if !note.localAttachmentIDs.contains(id) {
                do {
                    try notes.storeAttachment(id, of: noteID, from: file)
                } catch NoteRepositoryError.attachmentMismatch {
                    log.error("Dropped a damaged copy of NoteAttachment \(id)")
                }
            }
        }
        hasUnpublishedNoteChanges = true
    }

    /// The record is gone from iCloud, which Afterword only ever does to attachments (`deleteRemovedAttachments`).
    func didFindNoteRecordDeleted(_ kind: CloudKitSchema.NoteRecord) {
        switch kind {
        case .note(let id):
            // Deleted by hand in CloudKit. Kept as a deletion, and sent back as one, so no device brings it back.
            purgeNote(id)
            noteUploads.notes.insert(id)
        case .topic(let id):
            try? notes.deleteTopic(id)
            noteUploads.topics.insert(id)
        case .attachment(let id):
            let note = try? notes.listNotes(includeTrashed: true).first { $0.localAttachmentIDs.contains(id) }
            if let note { noteUploads.attachments[id] = note.id }
        }
        hasUnpublishedNoteChanges = true
    }

    /// Files are deleted from iCloud only once its copy of the note no longer has them.
    private func deleteRemovedAttachments(of server: NoteManifest) {
        let known = cachedServerContent(NoteManifest.self, of: .notes(.note(server.id)))?.removedAttachmentIDs ?? []
        for id in Set(server.removedAttachmentIDs).subtracting(known) {
            enqueueStrayDelete(CloudKitSchema.RecordKind.notes(.attachment(id)).recordID)
        }
    }

    /// Deletes a file from iCloud if its copy of the note is already without it. Otherwise that waits for the note's own
    /// save, so iCloud never lists a file it doesn't have.
    private func deleteAttachmentIfRemoved(_ id: UUID, from noteID: UUID) {
        guard let server = cachedServerContent(NoteManifest.self, of: .notes(.note(noteID))), server.removedAttachmentIDs.contains(id) else { return }
        enqueueStrayDelete(CloudKitSchema.RecordKind.notes(.attachment(id)).recordID)
    }

    private func purgeNote(_ id: UUID) {
        noteUploads.notes.remove(id)
        noteUploads.expired.remove(id)
        removeOutgoingText(of: id)
        do {
            try notes.purge(id)
        } catch NoteRepositoryError.noteNotFound {
            // Never here.
        } catch {
            log.error("Couldn't delete the files of Note \(id); trying again at the next launch: \(error)")
        }
        hasUnpublishedNoteChanges = true
    }

    func removeOutgoingText(of id: UUID) {
        for file in [outgoingTextURL(of: id), outgoingHistoryURL(of: id)] { try? FileManager.default.removeItem(at: file) }
    }

    private func outgoingTextURL(of id: UUID) -> URL {
        stagingDir.appendingPathComponent("upload-note-\(id.uuidString.lowercased()).md.gz")
    }

    private func outgoingHistoryURL(of id: UUID) -> URL {
        stagingDir.appendingPathComponent("upload-note-\(id.uuidString.lowercased())-history.json.gz")
    }
}
#endif
