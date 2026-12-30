import Foundation

/// The Private section's recordings and notes while it is unlocked. Letting go of this (and of what was read through it)
/// is what locking is: nothing under `Private/` opens without the keys in it.
public struct PrivateStores: Sendable {
    /// What a private recording's audio is called, whatever it was called before.
    public static let audioName = "audio"

    public let keys: PrivateKeyRing
    public let recordings: FileRecordingRepository
    public let notes: NoteRepository
    let replica: PrivateReplica

    public init(libraryRoot: URL, keys: PrivateKeyRing) {
        self.keys = keys
        replica = PrivateReplica(libraryRoot: libraryRoot)
        recordings = FileRecordingRepository(rootURL: replica.rootURL, keys: keys)
        notes = NoteRepository(rootURL: replica.rootURL, keys: keys)
    }

    /// Brings an item changed here and on another device together, as the open library does. The result is sealed anew, so
    /// it goes back to iCloud, where the other device takes it as it is. `base` is a note's or topic's sealed file as
    /// iCloud last had it. Returns the note that keeps the text that lost, when both devices wrote.
    @discardableResult
    public func merge(_ remote: PrivateContent, as item: PrivateItem, base: Data?, keptVersions: Bool = true) async throws -> PrivateItem? {
        switch item {
        case .recording: _ = try await recordings.mergeRemoteManifest(open(remote.main, item))
        case .transcript: _ = try await recordings.mergeRemoteTranscript(open(remote.main, item))
        case .summary: _ = try await recordings.mergeRemoteSummary(open(remote.main, item))
        case .topic: _ = try notes.merge(remote: open(remote.main, item), base: base.flatMap { try? open($0, item) })
        case .note(let id):
            var base: NoteManifest? = base.flatMap { try? open($0, item) }
            // This device didn't have the versions `base` tells of.
            if !keptVersions { base?.history = nil }
            return try notes.merge(remote: open(remote.main, item), text: text(of: remote, id), versions: versions(of: remote, id), base: base)
                .conflictCopy.map { .note($0.id) }
        case .audio, .attachment: throw SealedFileError.unreadableFormat
        }
        return nil
    }

    /// What this state of a recording or note says about it.
    public func recording(_ id: UUID, in content: PrivateContent) throws -> RecordingManifest { try open(content.main, .recording(id)) }
    public func note(_ id: UUID, in content: PrivateContent) throws -> NoteManifest { try open(content.main, .note(id)) }

    private func text(of note: PrivateContent, _ id: UUID) throws -> String {
        guard let text = note.text else { throw SealedFileError.unreadableFormat }
        return String(decoding: try SealedFile.open(text, path: path(replica.notes.textURL(for: id)), with: keys), as: UTF8.self)
    }

    private func versions(of note: PrivateContent, _ id: UUID) throws -> [NoteVersion] {
        try note.history.map { try NoteHistory.decode(SealedFile.open($0, path: path(replica.notes.historyURL(for: id)), with: keys)) } ?? []
    }

    private func open<T: Decodable>(_ sealed: Data, _ item: PrivateItem) throws -> T {
        let place = switch item {
        case .recording(let id), .audio(let id): replica.recordings.manifestURL(for: id)
        case .transcript(let id, let engineKey): replica.recordings.transcriptURL(for: id, engineKey: engineKey)
        case .summary(let id, let preset): replica.recordings.summaryURL(for: id, preset: preset)
        case .note(let id), .attachment(_, let id): replica.notes.manifestURL(for: id)
        case .topic(let id): replica.notes.topicURL(for: id)
        }
        return try AfterwordJSONCoding.makeDecoder().decode(T.self, from: SealedFile.open(sealed, path: path(place), with: keys))
    }

    private func path(_ url: URL) -> String { StoreFiles(root: replica.rootURL, keys: keys).path(url) }

    /// Every attachment that was taken off its note. Its file goes here at once; iCloud's copy is for the caller.
    public func removedAttachments() throws -> [PrivateItem] {
        try notes.listNotes(includeTrashed: true, includeTombstones: true).flatMap { note in
            note.manifest.removedAttachmentIDs.map { id in
                let item = PrivateItem.attachment(id, of: note.id)
                if let file = replica.fileURL(of: item) { try? FileManager.default.removeItem(at: file) }
                return item
            }
        }
    }
}
