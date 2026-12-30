import CryptoKit
import Foundation

/// One thing in the Private section that iCloud keeps as a record of its own. The name says what kind of thing it is and
/// nothing about what is in it.
public enum PrivateItem: Hashable, Sendable {
    case recording(UUID)
    case transcript(UUID, engineKey: String)
    case summary(UUID, SummaryPreset)
    case note(UUID)
    case topic(UUID)
    /// The large files, in a zone of their own (Invariant 3).
    case audio(UUID)
    case attachment(UUID, of: UUID)

    public var isAsset: Bool {
        switch self {
        case .audio, .attachment: true
        case .recording, .transcript, .summary, .note, .topic: false
        }
    }

    /// The recording or note this belongs to, whose deletion takes it along. Its own for one of those, and for a topic.
    public var owner: PrivateItem {
        switch self {
        case .recording(let id), .transcript(let id, _), .summary(let id, _), .audio(let id): .recording(id)
        case .note(let id), .attachment(_, let id): .note(id)
        case .topic: self
        }
    }

    public var name: String {
        switch self {
        case .recording(let id): "recording-\(id.lowercased)"
        case .transcript(let id, let engineKey): "transcript-\(id.lowercased)-\(engineKey)"
        case .summary(let id, let preset): "summary-\(id.lowercased)-\(preset.rawValue)"
        case .note(let id): "note-\(id.lowercased)"
        case .topic(let id): "topic-\(id.lowercased)"
        case .audio(let id): "audio-\(id.lowercased)"
        case .attachment(let id, let note): "attachment-\(note.lowercased)-\(id.lowercased)"
        }
    }

    /// Only a name spelled exactly as `name` writes it.
    public init?(name: String) {
        guard let dash = name.firstIndex(of: "-") else { return nil }
        let rest = name[name.index(after: dash)...]
        guard let id = UUID(uuidString: String(rest.prefix(36))) else { return nil }
        let detail = String(rest.dropFirst(37))
        let item: PrivateItem? = switch name[..<dash] {
        case "recording": .recording(id)
        case "transcript": detail == RecordingStoreLayout.sanitizeEngineKey(detail) ? .transcript(id, engineKey: detail) : nil
        case "summary": SummaryPreset(rawValue: detail).map { .summary(id, $0) }
        case "note": .note(id)
        case "topic": .topic(id)
        case "audio": .audio(id)
        case "attachment": UUID(uuidString: detail).map { .attachment($0, of: id) }
        default: nil
        }
        guard let item, item.name == name else { return nil }
        self = item
    }
}

private extension UUID {
    var lowercased: String { uuidString.lowercased() }
}

/// An item's files as they lie on disk and in iCloud: sealed, or for something deleted, a tombstone anyone may read.
public struct PrivateContent: Sendable, Equatable {
    public var main: Data
    /// A note's text. Its `main` is everything else about it.
    public var text: Data?
    /// A note's earlier versions. `main` changes whenever they do.
    public var history: Data?
    /// What tells one state of the item from another. Sealing the same thing twice gives two states.
    public let digest: String

    public init(main: Data, text: Data? = nil, history: Data? = nil) {
        self.main = main
        self.text = text
        self.history = history
        var hasher = SHA256()
        hasher.update(data: main)
        if let text { hasher.update(data: SHA256.hash(data: text).withUnsafeBytes { Data($0) }) }
        digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The files under `Private/` as a device without the key sees them. iCloud sync works on these, so everything keeps
/// moving between devices while the section is locked: a state iCloud had last can simply be replaced by a newer one, and
/// a deletion says nothing worth hiding. Only two changes to one item need the key (`PrivateStores.merge`).
public struct PrivateReplica: Sendable {
    public static let directoryName = "Private"

    public let rootURL: URL
    public let recordings: RecordingStoreLayout
    public let notes: NoteStoreLayout

    public init(libraryRoot: URL) {
        rootURL = libraryRoot.appendingPathComponent(Self.directoryName, isDirectory: true)
        recordings = RecordingStoreLayout(rootURL: rootURL)
        notes = NoteStoreLayout(rootURL: rootURL)
    }

    // MARK: - Reading

    /// Everything here, large files included.
    public func items() -> [PrivateItem] {
        ids(in: recordings.recordingsDirectoryURL).flatMap(items(ofRecording:))
            + ids(in: notes.notesDirectoryURL).flatMap(items(ofNote:))
            + names(in: notes.topicsDirectoryURL, extension: "json").compactMap(UUID.init(uuidString:)).map { .topic($0) }
    }

    public func items(ofRecording id: UUID) -> [PrivateItem] {
        [.recording(id), .audio(id)].filter { fileURL(of: $0) != nil }
            + names(in: recordings.transcriptsDirectoryURL(for: id), extension: "json").map { .transcript(id, engineKey: $0) }
            + names(in: recordings.summariesDirectoryURL(for: id), extension: "json").compactMap(SummaryPreset.init(rawValue:)).map { .summary(id, $0) }
    }

    public func items(ofNote id: UUID) -> [PrivateItem] {
        [.note(id)].filter { fileURL(of: $0) != nil }
            + names(in: notes.attachmentsDirectoryURL(for: id)).compactMap(UUID.init(uuidString:)).map { .attachment($0, of: id) }
    }

    public func content(of item: PrivateItem) throws -> PrivateContent? {
        switch item {
        case .note(let id): try lock(item) { try noteContent(id) }
        default: try read(item)
        }
    }

    private func read(_ item: PrivateItem) throws -> PrivateContent? {
        if case .note(let id) = item { return try noteContent(id) }
        guard let url = fileURL(of: item) else { return nil }
        return PrivateContent(main: try Data(contentsOf: url))
    }

    private func noteContent(_ id: UUID) throws -> PrivateContent? {
        guard exists(notes.manifestURL(for: id)) else { return nil }
        let main = try Data(contentsOf: notes.manifestURL(for: id))
        guard SealedFile.isSealed(main) else { return PrivateContent(main: main) }
        let history = notes.historyURL(for: id)
        return PrivateContent(
            main: main, text: try Data(contentsOf: notes.textURL(for: id)), history: exists(history) ? try Data(contentsOf: history) : nil
        )
    }

    /// The file an item is in, when it is here. A note's is its manifest.
    public func fileURL(of item: PrivateItem) -> URL? {
        let url: URL? = switch item {
        case .recording(let id): recordings.manifestURL(for: id)
        case .transcript(let id, let engineKey): recordings.transcriptURL(for: id, engineKey: engineKey)
        case .summary(let id, let preset): recordings.summaryURL(for: id, preset: preset)
        case .note(let id): notes.manifestURL(for: id)
        case .topic(let id): notes.topicURL(for: id)
        // The names in the section's folders say nothing: a recording's audio is always called this.
        case .audio(let id): file(named: PrivateStores.audioName, in: recordings.recordingDirectoryURL(for: id))
        case .attachment(let id, let note): file(named: id.uuidString, in: notes.attachmentsDirectoryURL(for: note))
        }
        return url.flatMap { exists($0) ? $0 : nil }
    }

    /// Whether the recording or note an item belongs to was deleted for good.
    public func isDeleted(_ item: PrivateItem) -> Bool {
        switch item.owner {
        case .recording(let id): recordingTombstone(try? Data(contentsOf: recordings.manifestURL(for: id)), id) != nil
        case .note(let id): noteTombstone(try? Data(contentsOf: notes.manifestURL(for: id)), id) != nil
        case .topic(let id): topicTombstone(try? Data(contentsOf: notes.topicURL(for: id)), id) != nil
        case .transcript, .summary, .audio, .attachment: false
        }
    }

    // MARK: - Writing

    public enum Outcome: Sendable, Equatable {
        case stored
        /// It is here already.
        case unchanged
        /// Deleted here, which stands.
        case deletedHere
        /// Changed here as well since iCloud last had it: `PrivateStores.merge` has to bring the two together.
        case conflict
    }

    /// Takes in an item from iCloud. `lastExchanged` is the digest of the state iCloud had last, as far as this device knows.
    public func store(_ remote: PrivateContent, as item: PrivateItem, lastExchanged: String?) throws -> Outcome {
        let isTombstone = try checked(remote, item)
        return try lock(item) {
            let local = try read(item)
            if isDeleted(item) {
                guard isTombstone else { return .deletedHere }
                // Each device may know of files the other doesn't: whoever cleans up iCloud needs them all.
                if case .note(let id) = item, let local, let mine = noteTombstone(local.main, id), let theirs = noteTombstone(remote.main, id) {
                    let both = NoteMerge.merge(local: (mine, ""), remote: (theirs, ""), base: nil).manifest
                    if both != theirs {
                        guard both != mine else { return .unchanged }
                        try write(PrivateContent(main: AfterwordJSONCoding.makeEncoder().encode(both)), as: item)
                        return .stored
                    }
                }
            } else if let local, !isTombstone {
                if local.digest == remote.digest {
                    guard case .note(let id) = item, local.history == nil, let history = remote.history else { return .unchanged }
                    // An Afterword that didn't know of versions left them out.
                    try place(history, at: notes.historyURL(for: id))
                    return .stored
                }
                guard local.digest == lastExchanged else { return .conflict }
            }
            try write(remote, as: item)
            if isTombstone { try removeFiles(of: item) }
            return .stored
        }
    }

    /// Puts a note that was moved out of the section here back as another device left it: it was changed there before iCloud
    /// heard of its deletion. Nothing else undoes one.
    public func bringBack(_ remote: PrivateContent, as item: PrivateItem) throws {
        _ = try checked(remote, item)
        try lock(item) { try write(remote, as: item) }
    }

    /// Puts a large file in its place. `fileExtension` is the one it had.
    public func storeAsset(from source: URL, as item: PrivateItem, fileExtension: String) throws {
        guard SealedFile.plainSize(of: source) != nil else { throw SealedFileError.damaged }
        let ext = fileExtension.count <= 12 && fileExtension.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } ? fileExtension.lowercased() : ""
        let folder: URL, name: String
        switch item {
        case .audio(let id): (folder, name) = (recordings.recordingDirectoryURL(for: id), PrivateStores.audioName)
        case .attachment(let id, let note): (folder, name) = (notes.attachmentsDirectoryURL(for: note), id.uuidString)
        case .recording, .transcript, .summary, .note, .topic: throw SealedFileError.unreadableFormat
        }
        try lock(item) {
            guard !isDeleted(item) else { return }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let temporary = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try FileManager.default.copyItem(at: source, to: temporary)
            let destination = folder.appendingPathComponent(ext.isEmpty ? name : "\(name).\(ext)")
            guard rename(temporary.path, destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    /// The record is gone from iCloud without a deletion by Afterword having been seen: everything goes, for good.
    /// Nothing for an item that has no tombstone of its own.
    public func deleteForGood(_ item: PrivateItem, at date: Date = Date()) throws {
        let encoder = AfterwordJSONCoding.makeEncoder()
        try lock(item) {
            guard !isDeleted(item) else { return }
            switch item {
            case .recording(let id):
                let blank = RecordingManifest(
                    id: id, createdAt: date, sourceDevice: .mac, audioFilename: "", durationMs: 0, audioByteCount: 0, audioSHA256: ""
                )
                try write(PrivateContent(main: encoder.encode(blank.strippedTombstone(deletedAt: date))), as: item)
            case .note(let id):
                var tombstone = NoteManifest(id: id, createdAt: date).strippedTombstone(deletedAt: date)
                tombstone.removedAttachmentIDs = names(in: notes.attachmentsDirectoryURL(for: id)).compactMap(UUID.init(uuidString:))
                try write(PrivateContent(main: encoder.encode(tombstone)), as: item)
            case .topic(let id):
                var tombstone = NoteTopic(id: id, name: "", createdAt: date)
                tombstone.deletedAt = tombstone.createdAt
                try write(PrivateContent(main: encoder.encode(tombstone)), as: item)
            case .transcript, .summary, .audio, .attachment:
                return
            }
            try removeFiles(of: item)
        }
    }

    /// The attachments a deleted note had.
    public func deletedAttachments(ofNote id: UUID) -> [UUID] {
        noteTombstone(try? Data(contentsOf: notes.manifestURL(for: id)), id)?.removedAttachmentIDs ?? []
    }

    // MARK: - Files

    /// Whether this is a tombstone. Anything else has to be sealed.
    private func checked(_ content: PrivateContent, _ item: PrivateItem) throws -> Bool {
        if SealedFile.isSealed(content.main) {
            if case .note = item, !(content.text.map(SealedFile.isSealed) ?? false) { throw SealedFileError.unreadableFormat }
            if let history = content.history, !SealedFile.isSealed(history) { throw SealedFileError.unreadableFormat }
            return false
        }
        let isTombstone = switch item {
        case .recording(let id): recordingTombstone(content.main, id) != nil
        case .note(let id): noteTombstone(content.main, id) != nil
        case .topic(let id): topicTombstone(content.main, id) != nil
        case .transcript, .summary, .audio, .attachment: false
        }
        guard isTombstone else { throw SealedFileError.unreadableFormat }
        return true
    }

    private func write(_ content: PrivateContent, as item: PrivateItem) throws {
        let url: URL
        switch item {
        case .recording(let id): url = recordings.manifestURL(for: id)
        case .transcript(let id, let engineKey): url = recordings.transcriptURL(for: id, engineKey: engineKey)
        case .summary(let id, let preset): url = recordings.summaryURL(for: id, preset: preset)
        case .topic(let id): url = notes.topicURL(for: id)
        case .note(let id):
            url = notes.manifestURL(for: id)
            if let history = content.history { try place(history, at: notes.historyURL(for: id)) }
            if let text = content.text { try place(text, at: notes.textURL(for: id)) }
        case .audio, .attachment: throw SealedFileError.unreadableFormat
        }
        try place(content.main, at: url)
    }

    private func place(_ data: Data, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    /// Everything but the tombstone.
    private func removeFiles(of item: PrivateItem) throws {
        let folder: URL
        switch item {
        case .recording(let id): folder = recordings.recordingDirectoryURL(for: id)
        case .note(let id): folder = notes.noteDirectoryURL(for: id)
        case .transcript, .summary, .topic, .audio, .attachment: return
        }
        for entry in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where entry.lastPathComponent != RecordingStoreLayout.manifestFilename {
            try FileManager.default.removeItem(at: entry)
        }
    }

    private func recordingTombstone(_ data: Data?, _ id: UUID) -> RecordingManifest? { tombstone(data) { $0.id == id && $0.isTombstoned } }
    private func noteTombstone(_ data: Data?, _ id: UUID) -> NoteManifest? { tombstone(data) { $0.id == id && $0.isTombstoned } }
    private func topicTombstone(_ data: Data?, _ id: UUID) -> NoteTopic? { tombstone(data) { $0.id == id && $0.isTombstoned } }

    private func tombstone<T: Decodable>(_ data: Data?, _ isOne: (T) -> Bool) -> T? {
        guard let data, !SealedFile.isSealed(data), let value = try? AfterwordJSONCoding.makeDecoder().decode(T.self, from: data) else { return nil }
        return isOne(value) ? value : nil
    }

    /// The lock its store takes to change it.
    private func lock<T>(_ item: PrivateItem, _ body: () throws -> T) throws -> T {
        let url = switch item {
        case .recording(let id), .transcript(let id, _), .summary(let id, _), .audio(let id): recordings.recordingLockURL(for: id)
        case .note(let id), .attachment(_, let id), .topic(let id): notes.lockURL(for: id)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard case .held(let lock) = ExclusiveFileLock.claim(url, waiting: true) else {
            throw CocoaError(.fileLocking, userInfo: [NSFilePathErrorKey: url.path])
        }
        return try withExtendedLifetime(lock, body)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func ids(in folder: URL) -> [UUID] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).compactMap(UUID.init(uuidString:))
    }

    /// The names of a folder's files without their extensions, and not of files still being written.
    private func names(in folder: URL, extension ext: String? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).compactMap { name in
            guard !name.hasPrefix("."), ext == nil || (name as NSString).pathExtension == ext else { return nil }
            return (name as NSString).deletingPathExtension
        }
    }

    private func file(named name: String, in folder: URL) -> URL? {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .first { !$0.hasPrefix(".") && ($0 as NSString).deletingPathExtension == name }
            .map { folder.appendingPathComponent($0) }
    }
}
