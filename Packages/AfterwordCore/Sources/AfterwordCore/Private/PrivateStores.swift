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
    /// iCloud last had it.
    public func merge(_ remote: PrivateContent, as item: PrivateItem, base: Data?) async throws {
        switch item {
        case .recording: _ = try await recordings.mergeRemoteManifest(open(remote.main, item))
        case .transcript: _ = try await recordings.mergeRemoteTranscript(open(remote.main, item))
        case .summary: _ = try await recordings.mergeRemoteSummary(open(remote.main, item))
        case .topic: _ = try notes.merge(remote: open(remote.main, item), base: base.flatMap { try? open($0, item) })
        case .note(let id):
            guard let text = remote.text else { throw SealedFileError.unreadableFormat }
            let plain = try SealedFile.open(text, path: path(replica.notes.textURL(for: id)), with: keys)
            _ = try notes.merge(remote: open(remote.main, item), text: String(decoding: plain, as: UTF8.self), base: base.flatMap { try? open($0, item) })
        case .audio, .attachment: throw SealedFileError.unreadableFormat
        }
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
