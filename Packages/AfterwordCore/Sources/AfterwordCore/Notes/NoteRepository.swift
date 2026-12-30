import Foundation
import Synchronization

/// Where notes are, beside `Recordings/`:
///
///     Notes/<id>/note.md                     the text, as Markdown
///     Notes/<id>/manifest.json               everything else about the note
///     Notes/<id>/history.json                earlier texts of it (`NoteHistory`)
///     Notes/<id>/attachments/<id>.<ext>      its files that are on this device
///     NoteTopics/<id>.json
public struct NoteStoreLayout: Sendable, Equatable {
    public let rootURL: URL

    public init(rootURL: URL) { self.rootURL = rootURL }

    public var notesDirectoryURL: URL { rootURL.appendingPathComponent("Notes", isDirectory: true) }
    public var topicsDirectoryURL: URL { rootURL.appendingPathComponent("NoteTopics", isDirectory: true) }

    public func noteDirectoryURL(for id: UUID) -> URL { notesDirectoryURL.appendingPathComponent(id.uuidString, isDirectory: true) }
    public func textURL(for id: UUID) -> URL { noteDirectoryURL(for: id).appendingPathComponent("note.md", isDirectory: false) }
    public func historyURL(for id: UUID) -> URL { noteDirectoryURL(for: id).appendingPathComponent("history.json", isDirectory: false) }
    public func manifestURL(for id: UUID) -> URL {
        noteDirectoryURL(for: id).appendingPathComponent("manifest.json", isDirectory: false)
    }
    public func attachmentsDirectoryURL(for id: UUID) -> URL {
        noteDirectoryURL(for: id).appendingPathComponent("attachments", isDirectory: true)
    }
    public func attachmentURL(_ attachment: NoteAttachment, of noteID: UUID) -> URL {
        attachmentsDirectoryURL(for: noteID).appendingPathComponent(attachment.storedFilename, isDirectory: false)
    }
    public func topicURL(for id: UUID) -> URL { topicsDirectoryURL.appendingPathComponent("\(id.uuidString).json", isDirectory: false) }

    /// Held while a note or topic is read and rewritten. Never deleted: see `RecordingStoreLayout.recordingLockURL`.
    func lockURL(for id: UUID) -> URL {
        rootURL.appendingPathComponent("NoteLocks", isDirectory: true).appendingPathComponent("\(id.uuidString).lock", isDirectory: false)
    }
}

public enum NoteRepositoryError: Error, Sendable, Equatable {
    case noteNotFound(UUID)
    /// Deleted for good, or in Recently Deleted where a live note is needed.
    case noteNotLive(UUID)
    case alreadyExists(UUID)
    /// The files are damaged, or from a newer Afterword.
    case unreadable(UUID)
    case attachmentNotFound(UUID)
    case attachmentMismatch(UUID)
    /// It has earlier versions, but an Afterword that didn't know of them brought it here. They are still to come from iCloud.
    case versionsNotHere(UUID)
}

/// What merging a note from iCloud changed.
public struct NoteMergeOutcome: Sendable, Equatable {
    public let note: StoredNote
    /// The copy made of a text that lost to the other device's.
    public let conflictCopy: StoredNote?
    /// The result isn't what iCloud has.
    public let needsUpload: Bool
}

/// Notes as plain files, for the app, its sync and the `afterword` CLI.
///
/// Every write takes the note's file lock and starts from what is on disk, so two threads, or the CLI beside the app,
/// never undo each other's changes. A `note.md` changed by any other program counts as an edit made when the file was.
public final class NoteRepository: Sendable {
    public let layout: NoteStoreLayout
    private let files: StoreFiles
    private let cache = Mutex<[UUID: (stamp: [Int], note: StoredNote)]>([:])

    /// With `keys`, every file here is sealed: the Private section's store.
    public init(rootURL: URL, keys: PrivateKeyRing? = nil) {
        layout = NoteStoreLayout(rootURL: rootURL)
        files = StoreFiles(root: rootURL, keys: keys)
    }

    // MARK: - Reading

    public func loadNote(_ id: UUID) throws -> StoredNote? {
        let stamp = stamp(of: id)
        if let hit = cache.withLock({ $0[id] }), hit.stamp == stamp { return hit.note }
        let note = try read(id)
        cache.withLock { $0[id] = note.map { (stamp, $0) } }
        return note
    }

    /// Every note that can be read. One that can't is left alone, and out.
    public func listNotes(includeTrashed: Bool = false, includeTombstones: Bool = false) throws -> [StoredNote] {
        let folder = layout.notesDirectoryURL.path
        guard FileManager.default.fileExists(atPath: folder) else { return [] }
        let ids = try FileManager.default.contentsOfDirectory(atPath: folder).compactMap(UUID.init(uuidString:))
        return ids.concurrentMap { try? self.loadNote($0) }.compactMap { $0 }.filter {
            (includeTrashed || !$0.manifest.isTrashed) && (includeTombstones || !$0.manifest.isTombstoned)
        }
    }

    public func loadTopic(_ id: UUID) throws -> NoteTopic? {
        let url = layout.topicURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let topic = try? files.decode(NoteTopic.self, at: url, isTombstone: \.isTombstoned)
        guard let topic, topic.id == id, topic.schemaVersion <= NoteTopic.currentSchemaVersion else { throw NoteRepositoryError.unreadable(id) }
        return topic
    }

    public func listTopics(includeTombstones: Bool = false) throws -> [NoteTopic] {
        let folder = layout.topicsDirectoryURL.path
        guard FileManager.default.fileExists(atPath: folder) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: folder)
            .compactMap { UUID(uuidString: ($0 as NSString).deletingPathExtension) }
            .compactMap { try? loadTopic($0) }
            .filter { includeTombstones || !$0.isTombstoned }
    }

    /// The live notes and topics.
    public func binder() throws -> NoteBinder { try NoteBinder(notes: listNotes(), topics: listTopics()) }

    // MARK: - Writing notes

    /// Saves a note made on this device. Never over one that is there, in any state.
    @discardableResult
    public func create(_ note: StoredNote) throws -> StoredNote {
        try withLock(note.id) {
            guard !FileManager.default.fileExists(atPath: layout.manifestURL(for: note.id).path) else {
                throw NoteRepositoryError.alreadyExists(note.id)
            }
            return try write(note.manifest, text: note.text)
        }
    }

    /// Changes what is said about a note, not its text. `isEdit` moves its date (pinning and Recently Deleted don't).
    @discardableResult
    public func update(_ id: UUID, isEdit: Bool = true, _ change: (inout NoteManifest) throws -> Void) throws -> StoredNote {
        try withLock(id) {
            let note = try undeleted(id)
            var manifest = note.manifest
            try change(&manifest)
            guard manifest != note.manifest else { return note }
            if isEdit { manifest.modifiedAt = Self.editDate(after: note.manifest) }
            return try write(manifest, text: note.text)
        }
    }

    /// Saves typed text. `base` is the text the typing started from. When the note says something else by now, lines
    /// added after `base` are kept under the typed text, and any other change is kept as a note of its own.
    @discardableResult
    public func saveText(_ text: String, of id: UUID, basedOn base: String? = nil) throws -> (note: StoredNote, conflictCopy: StoredNote?) {
        try withLock(id) {
            let stored = try undeleted(id)
            // Typing that was undone changes nothing, whatever the note says by now.
            guard text != stored.text, text != base else { return (stored, nil) }
            var manifest = stored.manifest
            manifest.modifiedAt = Self.editDate(after: manifest)
            guard let base, stored.text != base else { return (try write(manifest, text: text, replacing: stored), nil) }
            let added = stored.text.dropFirst(base.count)
            if !base.isEmpty, stored.text.hasPrefix(base), base.hasSuffix("\n") || added.hasPrefix("\n") {
                let both = text + (text.hasSuffix("\n") || added.hasPrefix("\n") ? "" : "\n") + added
                return (try write(manifest, text: both, replacing: stored), nil)
            }
            let copy = NoteMerge.isContained(stored.text, in: text) ? nil : try keep(stored.text, from: stored.manifest, modifiedAt: stored.modifiedAt)
            return (try write(manifest, text: text, replacing: stored), copy)
        }
    }

    /// Adds text at the end of a live note.
    @discardableResult
    public func append(_ text: String, to id: UUID) throws -> StoredNote {
        try withLock(id) {
            let note = try undeleted(id)
            guard note.manifest.isLive else { throw NoteRepositoryError.noteNotLive(id) }
            var manifest = note.manifest
            manifest.modifiedAt = Self.editDate(after: manifest)
            return try write(manifest, text: NoteText.appending(text, to: note.text), replacing: note)
        }
    }

    @discardableResult
    public func trash(_ id: UUID, at date: Date = Date()) throws -> StoredNote {
        try update(id, isEdit: false) { $0.trashedAt = $0.trashedAt ?? AfterwordJSONCoding.millisecondRounded(date) }
    }

    @discardableResult
    public func restore(_ id: UUID) throws -> StoredNote {
        try update(id, isEdit: false) {
            guard !$0.isExpired else { throw NoteRepositoryError.noteNotLive(id) }
            $0.trashedAt = nil
        }
    }

    /// Deletes a note for good. What stays is a tombstone, written before anything is removed, so the ID never comes back.
    /// With `trashedAt`, only if it is still in Recently Deleted since then: one restored in the meantime is kept.
    @discardableResult
    public func purge(_ id: UUID, at date: Date = Date(), ifTrashedAt trashedAt: Date? = nil) throws -> StoredNote {
        try withLock(id) {
            guard let note = try read(id) else { throw NoteRepositoryError.noteNotFound(id) }
            if note.manifest.isTombstoned {
                // Nothing, unless Afterword stopped halfway through this.
                removeFiles(of: id)
                return note
            }
            if let trashedAt, note.manifest.trashedAt != trashedAt { return note }
            return try write(note.manifest.strippedTombstone(deletedAt: date), text: "")
        }
    }

    /// The same, but only while the note still is what was copied elsewhere. False when it has changed since.
    func purge(copied note: StoredNote) throws -> Bool {
        try withLock(note.id) {
            guard let current = try read(note.id), !current.manifest.isTombstoned else { return true }
            guard current == note else { return false }
            _ = try write(current.manifest.strippedTombstone(deletedAt: Date()), text: "")
            return true
        }
    }

    // MARK: - Earlier versions

    /// The earlier texts of a note, the oldest first.
    public func versions(of id: UUID) throws -> [NoteVersion] {
        if let history = try history(of: id) { return try Self.versions(in: history) }
        guard try read(id)?.manifest.history == nil else { throw NoteRepositoryError.versionsNotHere(id) }
        return []
    }

    /// The same as one piece of data, for iCloud. Nil when there are none.
    public func history(of id: UUID) throws -> Data? {
        let url = layout.historyURL(for: id)
        return FileManager.default.fileExists(atPath: url.path) ? try files.data(at: url) : nil
    }

    public static func versions(in history: Data) throws -> [NoteVersion] { try NoteHistory.decode(history) }

    /// Puts an earlier text back. The one it replaces is kept as a version, so this can be undone the same way.
    @discardableResult
    public func restoreVersion(_ version: NoteVersion, of id: UUID) throws -> StoredNote {
        try withLock(id) {
            let note = try undeleted(id)
            guard note.manifest.isLive else { throw NoteRepositoryError.noteNotLive(id) }
            guard version.text != note.text else { return note }
            var manifest = note.manifest
            manifest.modifiedAt = Self.editDate(after: manifest)
            return try write(
                manifest, text: version.text, versions: NoteHistory.adding(note.text, from: note.modifiedAt, to: versions(of: id), at: Date())
            )
        }
    }

    // MARK: - Attachments

    /// An attached file any app can read: the file itself, or, from a store that seals its files, an opened copy in
    /// `folder`, which is the caller's to delete.
    public func openAttachment(_ attachment: NoteAttachment, of noteID: UUID, in folder: URL) throws -> URL {
        try files.open(layout.attachmentURL(attachment, of: noteID), in: folder)
    }

    /// Copies a file onto a live note. Call off the main thread: it can be large.
    @discardableResult
    public func addAttachment(
        from source: URL, to noteID: UUID, id: UUID = UUID(), filename: String, contentType: String, pixelSize: (width: Int, height: Int)? = nil
    ) throws -> StoredNote {
        func attachment(_ byteCount: Int64, _ sha256: String) -> NoteAttachment {
            NoteAttachment(
                id: id, filename: filename, contentType: contentType, byteCount: byteCount, sha256: sha256,
                pixelWidth: pixelSize?.width, pixelHeight: pixelSize?.height
            )
        }
        let destination = layout.attachmentURL(attachment(0, ""), of: noteID)
        let staged = try stage(source, for: noteID, destination)
        defer { try? FileManager.default.removeItem(at: staged.url) }
        let attachment = attachment(staged.byteCount, staged.sha256)
        return try withLock(noteID) {
            let note = try undeleted(noteID)
            guard note.manifest.isLive else { throw NoteRepositoryError.noteNotLive(noteID) }
            try Self.move(staged.url, to: destination)
            var manifest = note.manifest
            manifest.attachments.append(attachment)
            manifest.modifiedAt = Self.editDate(after: manifest)
            return try write(manifest, text: note.text)
        }
    }

    /// Puts in place the file of an attachment the note already lists: a download. Checked against its SHA-256.
    @discardableResult
    public func storeAttachment(_ attachmentID: UUID, of noteID: UUID, from source: URL) throws -> StoredNote {
        func listed() throws -> NoteAttachment {
            guard let attachment = try undeleted(noteID).attachments.first(where: { $0.id == attachmentID }) else {
                throw NoteRepositoryError.attachmentNotFound(attachmentID)
            }
            return attachment
        }
        let staged = try stage(source, for: noteID, layout.attachmentURL(listed(), of: noteID))
        defer { try? FileManager.default.removeItem(at: staged.url) }
        return try withLock(noteID) {
            let note = try undeleted(noteID)
            let attachment = try listed()
            guard staged.byteCount == attachment.byteCount, staged.sha256 == attachment.sha256 else {
                throw NoteRepositoryError.attachmentMismatch(attachmentID)
            }
            try Self.move(staged.url, to: layout.attachmentURL(attachment, of: noteID))
            return try read(noteID) ?? note
        }
    }

    /// Copied next to where it goes, then renamed, so nothing ever reads part of a file.
    private func stage(_ source: URL, for noteID: UUID, _ destination: URL) throws -> (url: URL, byteCount: Int64, sha256: String) {
        // Before a folder is made for a note that isn't there.
        _ = try undeleted(noteID)
        let folder = layout.attachmentsDirectoryURL(for: noteID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        do {
            try files.copy(source, to: url, for: destination)
            return (url, try files.byteCount(at: url), try files.sha256(of: url, for: destination))
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func move(_ staged: URL, to destination: URL) throws {
        guard rename(staged.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    // MARK: - Topics

    /// `base` is the topic the changes were made to. What changed on it elsewhere since is kept.
    @discardableResult
    public func saveTopic(_ topic: NoteTopic, basedOn base: NoteTopic? = nil) throws -> NoteTopic {
        try withLock(topic.id) {
            let existing = try loadTopic(topic.id)
            guard existing?.isTombstoned != true else { throw NoteRepositoryError.noteNotLive(topic.id) }
            guard topic != existing else { return topic }
            var saved = topic
            if let existing {
                saved.modifiedAt = Self.editDate(after: existing.modifiedAt)
                if let base { saved = NoteMerge.merge(local: saved, remote: existing, base: base) }
            }
            try write(saved)
            return saved
        }
    }

    /// Deletes a topic for good. Its notes stay, and drop out of it by themselves.
    public func deleteTopic(_ id: UUID, at date: Date = Date()) throws {
        try withLock(id) {
            guard let topic = try loadTopic(id), !topic.isTombstoned else { return }
            var tombstone = NoteTopic(id: id, name: "", createdAt: topic.createdAt)
            tombstone.modifiedAt = Self.editDate(after: topic.modifiedAt)
            tombstone.deletedAt = AfterwordJSONCoding.millisecondRounded(date)
            try write(tombstone)
        }
    }

    // MARK: - iCloud

    /// Puts a note that was moved away here back as another device left it, if that one wrote in it or attached something
    /// before iCloud heard of its deletion. Nothing else undoes one. Nil when it stays deleted. `base` is as in `merge`.
    public func bringBack(_ remote: NoteManifest, text: String, versions: [NoteVersion] = [], base: NoteManifest?) throws -> StoredNote? {
        try withLock(remote.id) {
            let history = try NoteHistory.summary(of: versions, encoded: NoteHistory.encode(versions))
            guard !remote.isTombstoned, let here = try read(remote.id)?.manifest, here.isTombstoned,
                  remote.textSHA256 != base?.textSHA256 || remote.fields != base?.fields
                  || remote.attachments.contains(where: { !here.removedAttachmentIDs.contains($0.id) })
                  // It says what it did, but said something else in between.
                  || (history != nil && history != base?.history) else { return nil }
            return try write(remote, text: text, versions: versions)
        }
    }

    /// Applies a note from iCloud, with its earlier versions. `base` is the last copy exchanged with it (`NoteMerge`). A note
    /// deleted on either side stays deleted, and its files go.
    public func merge(remote: NoteManifest, text: String, versions: [NoteVersion] = [], base: NoteManifest?) throws -> NoteMergeOutcome {
        var remote = remote
        remote.textSHA256 = NoteText.digest(text)
        return try withLock(remote.id) {
            guard let local = try read(remote.id) else {
                let note = try write(remote, text: text, versions: versions)
                return NoteMergeOutcome(note: note, conflictCopy: nil, needsUpload: note.manifest != remote)
            }
            let merged = NoteMerge.merge(local: (local.manifest, local.text), remote: (remote, text), base: base)
            let copy = try merged.losing.flatMap { try keep($0.text, from: merged.manifest, modifiedAt: $0.modifiedAt) }
            var manifest = merged.manifest
            // Only an Afterword from before there were versions leaves them out of a note that has some.
            let theirs = try NoteHistory.summary(of: versions, encoded: NoteHistory.encode(versions))
            var history: [NoteVersion]?
            if !manifest.isTombstoned {
                manifest.history = local.manifest.history
                let isHere = FileManager.default.fileExists(atPath: layout.historyURL(for: remote.id).path)
                if theirs != nil, local.manifest.history != nil, !isHere {
                    history = versions
                } else if theirs != nil, theirs != local.manifest.history, theirs != base?.history {
                    let mine = try self.versions(of: remote.id)
                    let isNewer = local.manifest.history == base?.history && !NoteHistory.isUnknown(anyOf: mine, to: versions)
                    history = isNewer ? versions : NoteHistory.merge(mine, versions)
                }
            }
            let isUnchanged = manifest == local.manifest && merged.text == local.text && history == nil
            let note = isUnchanged ? local : try write(manifest, text: merged.text, versions: history)
            return NoteMergeOutcome(note: note, conflictCopy: copy, needsUpload: note.manifest != remote || note.text != text)
        }
    }

    public func merge(remote: NoteTopic, base: NoteTopic?) throws -> (topic: NoteTopic, needsUpload: Bool) {
        try withLock(remote.id) {
            let local = try loadTopic(remote.id)
            let merged = local.map { NoteMerge.merge(local: $0, remote: remote, base: base) } ?? remote
            if merged != local { try write(merged) }
            return (merged, merged != remote)
        }
    }

    /// Keeps a text that lost as a note beside the one that won. Nil when that was done before. Always before the winner
    /// is written, with that note's lock held: stopping in between leaves a copy too many, never a text too few.
    @discardableResult
    func keep(_ text: String, from note: NoteManifest, modifiedAt: Date) throws -> StoredNote? {
        var manifest = NoteManifest(id: NoteMerge.conflictCopyID(of: note.id, text: text), createdAt: note.createdAt)
        manifest.modifiedAt = modifiedAt
        manifest.topicIDs = note.topicIDs
        manifest.parentID = note.parentID
        manifest.fields = note.fields
        do {
            return try create(StoredNote(manifest: manifest, text: NoteText.titled(text, adding: "(conflicting copy)")))
        } catch NoteRepositoryError.alreadyExists {
            return nil
        }
    }

    // MARK: - Changes made outside the app

    /// Tells a running Afterword that another process changed notes: it watches this folder.
    public func signalChange() throws {
        try FileManager.default.createDirectory(at: layout.notesDirectoryURL, withIntermediateDirectories: true)
        try Data(UUID().uuidString.utf8).write(to: layout.notesDirectoryURL.appendingPathComponent(".changed"), options: .atomic)
    }

    // MARK: - Files

    private func undeleted(_ id: UUID) throws -> StoredNote {
        guard let note = try read(id) else { throw NoteRepositoryError.noteNotFound(id) }
        guard !note.manifest.isTombstoned else { throw NoteRepositoryError.noteNotLive(id) }
        return note
    }

    /// Writes a text over `note`'s, which stays as a version when that is due.
    private func write(_ manifest: NoteManifest, text: String, replacing note: StoredNote) throws -> StoredNote {
        let now = Date()
        guard text != note.text, NoteHistory.shouldKeep(note, replacedBy: text, at: now) else { return try write(manifest, text: text) }
        // Earlier versions that can't be read are no reason to refuse what was typed.
        let versions = (try? versions(of: note.id)).map { NoteHistory.adding(note.text, from: note.modifiedAt, to: $0, at: now) }
        return try write(manifest, text: text, versions: versions)
    }

    /// The text goes first: a crash in between leaves it newer than its manifest, which reads as an edit, never as a loss.
    /// For a tombstone the manifest goes first, so its files are never gone from a note that is still there. `versions`
    /// replaces the note's history, before anything else.
    private func write(_ manifest: NoteManifest, text: String, versions: [NoteVersion]? = nil) throws -> StoredNote {
        var manifest = manifest
        manifest.textSHA256 = NoteText.digest(text)
        if let versions, !manifest.isTombstoned {
            let encoded = try NoteHistory.encode(versions)
            manifest.history = NoteHistory.summary(of: versions, encoded: encoded)
            if !versions.isEmpty { try files.write(encoded, to: layout.historyURL(for: manifest.id)) }
        }
        if !manifest.isTombstoned { try files.write(Data(text.utf8), to: layout.textURL(for: manifest.id)) }
        try files.write(manifest, to: layout.manifestURL(for: manifest.id), inTheClear: manifest.isTombstoned)
        if manifest.isTombstoned { removeFiles(of: manifest.id) } else { removeUnlistedAttachments(manifest) }
        return StoredNote(manifest: manifest, text: text, localAttachmentIDs: localAttachments(manifest))
    }

    private func removeFiles(of tombstone: UUID) {
        try? FileManager.default.removeItem(at: layout.textURL(for: tombstone))
        try? FileManager.default.removeItem(at: layout.historyURL(for: tombstone))
        try? FileManager.default.removeItem(at: layout.attachmentsDirectoryURL(for: tombstone))
    }

    private func removeUnlistedAttachments(_ manifest: NoteManifest) {
        guard !manifest.removedAttachmentIDs.isEmpty else { return }
        let removed = Set(manifest.removedAttachmentIDs.map(\.uuidString))
        let folder = layout.attachmentsDirectoryURL(for: manifest.id)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where removed.contains((name as NSString).deletingPathExtension) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private func write(_ topic: NoteTopic) throws {
        try files.write(topic, to: layout.topicURL(for: topic.id), inTheClear: topic.isTombstoned)
    }

    private func withLock<T>(_ id: UUID, _ body: () throws -> T) throws -> T {
        let url = layout.lockURL(for: id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard case .held(let lock) = ExclusiveFileLock.claim(url, waiting: true) else {
            throw CocoaError(.fileLocking, userInfo: [NSFilePathErrorKey: url.path])
        }
        return try withExtendedLifetime(lock, body)
    }

    /// Now, and never at or before the last edit: a clock set back mustn't make an edit look older than what it changed.
    private static func editDate(after manifest: NoteManifest) -> Date { editDate(after: manifest.modifiedAt) }

    private static func editDate(after date: Date) -> Date {
        AfterwordJSONCoding.millisecondRounded(max(Date(), date.addingTimeInterval(0.001)))
    }

    private func read(_ id: UUID) throws -> StoredNote? {
        let manifestURL = layout.manifestURL(for: id)
        guard FileManager.default.fileExists(atPath: manifestURL.path) else { return nil }
        guard var manifest = try? files.decode(NoteManifest.self, at: manifestURL, isTombstone: \.isTombstoned), manifest.id == id,
              manifest.schemaVersion <= NoteManifest.currentSchemaVersion else { throw NoteRepositoryError.unreadable(id) }
        guard !manifest.isTombstoned else { return StoredNote(manifest: manifest, text: "") }
        let textURL = layout.textURL(for: id)
        // A text that is missing or not UTF-8 is a problem with the file, never an edit that emptied the note.
        guard let bytes = try? files.data(at: textURL), let text = String(data: bytes, encoding: .utf8) else {
            throw NoteRepositoryError.unreadable(id)
        }
        let digest = NoteText.digest(text)
        if digest != manifest.textSHA256 {
            let changed = try? textURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            manifest.textSHA256 = digest
            manifest.modifiedAt = max(manifest.modifiedAt, AfterwordJSONCoding.millisecondRounded(changed ?? Date()))
        }
        return StoredNote(manifest: manifest, text: text, localAttachmentIDs: localAttachments(manifest))
    }

    private func localAttachments(_ manifest: NoteManifest) -> Set<UUID> {
        Set(manifest.attachments.filter {
            (try? files.byteCount(at: layout.attachmentURL($0, of: manifest.id))) == $0.byteCount
        }.map(\.id))
    }

    /// When the note's folder, text and attachments last changed. Its manifest is always replaced, which moves the folder.
    private func stamp(of id: UUID) -> [Int] {
        [layout.noteDirectoryURL(for: id), layout.textURL(for: id), layout.attachmentsDirectoryURL(for: id)].flatMap { url -> [Int] in
            var info = stat()
            guard stat(url.path, &info) == 0 else { return [0, 0] }
            return [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        }
    }
}

/// Calls `onChange` when something is added to, renamed in or removed from a folder. `NoteRepository.signalChange` is.
public final class FolderWatcher: Sendable {
    private let source: any DispatchSourceFileSystemObject

    public init?(_ folder: URL, onChange: @escaping @Sendable () -> Void) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(folder.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .global(qos: .utility))
        source.setEventHandler(handler: onChange)
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    deinit { source.cancel() }
}
