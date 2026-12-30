import Foundation

/// Recordings and notes on their way into the Private section or out of it. It is written down before anything is copied
/// and until iCloud has the copies, so a move that was interrupted is finished, and the only copy of something is never
/// the one being deleted.
public struct PrivateMove: Codable, Equatable, Sendable, Identifiable {
    public enum Direction: String, Codable, Sendable {
        case intoPrivate, outOfPrivate
    }

    public enum Step: String, Codable, Sendable {
        /// The originals are as they were.
        case copying
        /// Every copy was read back and matched. The originals are being deleted, for good.
        case deletingOriginals
        /// They are gone here. iCloud hears of it once it has the copies.
        case waitingForCloud
        /// iCloud has the copies, but not yet every deletion. A note that another device changed before that stays.
        case deletingInCloud
    }

    public let id: UUID
    public let direction: Direction
    /// The originals, and the new ID each gets. An ID is never used on both sides: the one that was left is deleted for
    /// good, and stays so (Invariant 4).
    public internal(set) var recordings: [UUID: UUID] = [:]
    public internal(set) var notes: [UUID: UUID] = [:]
    public internal(set) var step = Step.copying

    /// Nothing of it is left to do on this device.
    public var isDoneHere: Bool { step == .waitingForCloud || step == .deletingInCloud }
}

/// Where moves in progress are written down: IDs and nothing else.
public struct PrivateMoveJournal: Sendable {
    let folder: URL

    public init(libraryRoot: URL) {
        folder = PrivateReplica(libraryRoot: libraryRoot).rootURL.appendingPathComponent("Moves", isDirectory: true)
    }

    public func moves() -> [PrivateMove] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .compactMap { try? AfterwordJSONCoding.makeDecoder().decode(PrivateMove.self, from: Data(contentsOf: $0)) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func save(_ move: PrivateMove) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try AfterwordJSONCoding.makeEncoder().encode(move).write(to: url(move), options: .atomic)
    }

    /// iCloud has the copies: it may hear of the deletion.
    public func release(_ move: PrivateMove) throws {
        var move = move
        move.step = .deletingInCloud
        try save(move)
    }

    /// iCloud has the deletion too, or there is no iCloud to wait for.
    public func finish(_ move: PrivateMove) throws { try FileManager.default.removeItem(at: url(move)) }

    private func url(_ move: PrivateMove) -> URL { folder.appendingPathComponent("\(move.id.uuidString).json") }
}

public enum PrivateMoveError: Error, Sendable, Equatable {
    /// Its audio or an attachment isn't on this device.
    case fileNotHere(UUID)
    /// What was read back isn't what was written.
    case copyDoesNotMatch(UUID)
    /// It kept changing while it was copied.
    case stillChanging(UUID)
    /// Something of it can't be read here, so it wouldn't come along.
    case unreadable(UUID)
}

/// Moves recordings and notes between the open library and the Private section: copy, read back, delete for good.
public struct PrivateMover: Sendable {
    private let openRecordings: FileRecordingRepository
    private let openNotes: NoteRepository
    private let stores: PrivateStores
    private let journal: PrivateMoveJournal
    /// For opened copies, while they are read.
    private let scratch: URL

    public init(libraryRoot: URL, recordings: FileRecordingRepository, notes: NoteRepository, stores: PrivateStores, scratch: URL) {
        (openRecordings, openNotes, self.stores, self.scratch) = (recordings, notes, stores, scratch)
        journal = PrivateMoveJournal(libraryRoot: libraryRoot)
    }

    /// The recordings that go along with these: every capture of the same event, those in Recently Deleted included, or
    /// one of them would stay behind with what was said.
    public static func wholeGroups(of ids: Set<UUID>, in manifests: some Collection<RecordingManifest>) -> [UUID] {
        let groups = Set(manifests.filter { ids.contains($0.id) }.compactMap(\.captureGroupID))
        return manifests.filter { !$0.isTombstoned && (ids.contains($0.id) || $0.captureGroupID.map(groups.contains) == true) }.map(\.id)
    }

    /// Writes a move down. Every audio file and attachment in it has to be on this device.
    public func begin(_ direction: PrivateMove.Direction, recordings: [UUID], notes: [UUID]) async throws -> PrivateMove {
        var move = PrivateMove(id: UUID(), direction: direction)
        let (sourceRecordings, sourceNotes) = source(of: move)
        for id in recordings {
            guard let recording = try await sourceRecordings.loadRecording(id: id), !recording.manifest.isTombstoned else { continue }
            guard recording.audioURL != nil else { throw PrivateMoveError.fileNotHere(id) }
            guard await !sourceRecordings.hasUnreadableFiles(id) else { throw PrivateMoveError.unreadable(id) }
            move.recordings[id] = newID(id, move)
        }
        for id in notes {
            guard let note = try sourceNotes.loadNote(id), !note.manifest.isTombstoned else { continue }
            guard note.localAttachmentIDs.count == note.attachments.count else { throw PrivateMoveError.fileNotHere(id) }
            move.notes[id] = newID(id, move)
        }
        try journal.save(move)
        return move
    }

    /// Carries a move on from wherever it stopped. Each step can be done again.
    public func run(_ move: PrivateMove) async throws -> PrivateMove {
        var move = move
        let (sourceRecordings, sourceNotes) = source(of: move)
        // Whatever arrives after its copy was made (a transcript that was being written, say) is copied too: an original is
        // deleted only as it was copied.
        for _ in 0..<5 {
            var recordings: [StoredRecording] = []
            var notes: [StoredNote] = []
            for id in move.recordings.keys {
                guard let recording = try await sourceRecordings.loadRecording(id: id) else { continue }
                guard !recording.manifest.isTombstoned else {
                    // Its files go now, if Afterword stopped before all of them were gone.
                    try await sourceRecordings.purgeToTombstone(id: id)
                    continue
                }
                try await copy(recording, move)
                recordings.append(recording)
            }
            for id in move.notes.keys {
                guard let note = try sourceNotes.loadNote(id) else { continue }
                guard !note.manifest.isTombstoned else {
                    try sourceNotes.purge(id)
                    continue
                }
                try copy(note, move)
                notes.append(note)
            }
            move.step = .deletingOriginals
            try journal.save(move)
            var isComplete = true
            for recording in recordings where try await !sourceRecordings.purgeToTombstone(copied: recording) { isComplete = false }
            for note in notes where try !sourceNotes.purge(copied: note) { isComplete = false }
            if isComplete {
                move.step = .waitingForCloud
                try journal.save(move)
                return move
            }
        }
        throw PrivateMoveError.stillChanging(move.id)
    }

    private func source(of move: PrivateMove) -> (FileRecordingRepository, NoteRepository) {
        move.direction == .intoPrivate ? (openRecordings, openNotes) : (stores.recordings, stores.notes)
    }

    private func destination(of move: PrivateMove) -> (FileRecordingRepository, NoteRepository) {
        move.direction == .intoPrivate ? (stores.recordings, stores.notes) : (openRecordings, openNotes)
    }

    /// Made from the old one with the key: two devices that move the same recording end up with one copy, and no one else
    /// can tell which it was.
    private func newID(_ id: UUID, _ move: PrivateMove) -> UUID { stores.keys.sealing.derivedID(move.direction.rawValue, id) }

    // MARK: - Recordings

    private func copy(_ recording: StoredRecording, _ move: PrivateMove) async throws {
        let old = recording.manifest
        guard let id = move.recordings[old.id] else { return }
        let (source, _) = source(of: move), (destination, _) = destination(of: move)
        let manifest = RecordingManifest(
            id: id, createdAt: old.createdAt, sourceDevice: old.sourceDevice,
            audioFilename: [PrivateStores.audioName, (old.audioFilename as NSString).pathExtension.lowercased()].joined(separator: "."),
            durationMs: old.durationMs, audioByteCount: old.audioByteCount, audioSHA256: old.audioSHA256,
            localeIdentifier: old.localeIdentifier, endReason: old.endReason,
            continuationOf: old.continuationOf.map { move.recordings[$0] ?? $0 },
            title: old.title, titleModifiedAt: old.titleModifiedAt, trashedAt: old.trashedAt, trashedModifiedAt: old.trashedModifiedAt,
            // Not one of the December 2026 import's anymore, nor are its transcripts: those wait for the import's approval
            // before they upload.
            origin: old.origin.map {
                RecordingOrigin(
                    app: $0.app, via: $0.via, sourceID: $0.sourceID, originalFilename: $0.originalFilename, originalSHA256: $0.originalSHA256,
                    importBatchID: nil, importedAt: $0.importedAt, captureDevice: $0.captureDevice, alsoIn: $0.alsoIn, alternateTitles: $0.alternateTitles
                )
            },
            recordedAt: old.recordedAt, tags: old.tags, tagsModifiedAt: old.tagsModifiedAt,
            // Never "Use for testing", on either side: that is asked for again.
            captureGroupID: old.captureGroupID.map { newID($0, move) }, audioLayout: old.audioLayout, callApp: old.callApp
        )
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let audio = try source.openAudio(of: recording, in: scratch)
        defer { if audio != recording.audioURL { try? FileManager.default.removeItem(at: audio) } }
        // Both check the audio's SHA-256 before it is written and again from the disk.
        if try await destination.manifestState(id: id) == nil {
            _ = try await destination.saveRecording(manifest: manifest, audioSourceURL: audio)
        } else {
            _ = try await destination.mergeRemoteManifest(manifest)
            try await destination.attachLocalAudio(id: id, audioSourceURL: audio)
        }
        for transcript in recording.transcriptsByEngine.values {
            _ = try await destination.mergeRemoteTranscript(transcript.moved(to: id))
        }
        for summary in recording.summaries.values {
            _ = try await destination.mergeRemoteSummary(RecordingSummary(
                schemaVersion: summary.schemaVersion, recordingId: id, preset: summary.preset, text: summary.text, generatedAt: summary.generatedAt,
                provider: summary.provider, providerName: summary.providerName, sourceEngine: summary.sourceEngine, sourceHash: summary.sourceHash
            ))
        }
        guard let copy = try await destination.loadRecording(id: id), copy.audioURL != nil, copy.manifest.audioSHA256 == old.audioSHA256,
              Set(recording.transcriptsByEngine.keys).isSubset(of: copy.transcriptsByEngine.keys),
              Set(recording.summaries.keys).isSubset(of: copy.summaries.keys) else { throw PrivateMoveError.copyDoesNotMatch(old.id) }
    }

    // MARK: - Notes

    private func copy(_ note: StoredNote, _ move: PrivateMove) throws {
        guard let id = move.notes[note.id] else { return }
        let (_, source) = source(of: move), (_, destination) = destination(of: move)
        var manifest = NoteManifest(id: id, createdAt: note.createdAt)
        manifest.modifiedAt = note.modifiedAt
        manifest.topicIDs = try note.topicIDs.compactMap { try topic($0, from: source, to: destination, move) }
        // Without its parent, a sub-note is a note of its own.
        manifest.parentID = note.parentID.flatMap { move.notes[$0] }
        manifest.fields = note.fields
        manifest.isPinned = note.isPinned
        manifest.recordingID = note.manifest.recordingID.map { move.recordings[$0] ?? $0 }
        manifest.trashedAt = note.manifest.trashedAt
        manifest.attachments = note.attachments.map {
            NoteAttachment(
                id: newID($0.id, move), filename: $0.filename, contentType: $0.contentType, byteCount: $0.byteCount, sha256: $0.sha256,
                addedAt: $0.addedAt, pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight
            )
        }
        let versions = try source.versions(of: note.id)
        _ = try destination.merge(remote: manifest, text: note.text, versions: versions, base: nil)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        for (old, new) in zip(note.attachments, manifest.attachments) {
            let original = source.layout.attachmentURL(old, of: note.id)
            let file = try source.openAttachment(old, of: note.id, in: scratch)
            defer { if file != original { try? FileManager.default.removeItem(at: file) } }
            // Checks the file's SHA-256, as it is on the disk.
            _ = try destination.storeAttachment(new.id, of: id, from: file)
        }
        guard let copy = try destination.loadNote(id), copy.text == note.text, copy.localAttachmentIDs.count == note.attachments.count,
              try destination.versions(of: id).count >= versions.count else {
            throw PrivateMoveError.copyDoesNotMatch(note.id)
        }
    }

    /// The topic of the same name and place on the other side, made there if it is missing. The original stays.
    private func topic(_ id: UUID, from source: NoteRepository, to destination: NoteRepository, _ move: PrivateMove) throws -> UUID? {
        let sourceBinder = try NoteBinder(topics: source.listTopics())
        var parent: UUID?
        for original in sourceBinder.topicLineage(id) {
            let binder = try NoteBinder(topics: destination.listTopics())
            if let same = binder.childTopics(of: parent).first(where: { $0.name.localizedCaseInsensitiveCompare(original.name) == .orderedSame }) {
                parent = same.id
                continue
            }
            let derived = newID(original.id, move)
            let topic = NoteTopic(
                id: try destination.loadTopic(derived) == nil ? derived : UUID(), name: original.name, parentID: parent, icon: original.icon,
                color: original.color, template: original.template
            )
            parent = try destination.saveTopic(topic).id
        }
        return parent
    }
}

private extension Transcript {
    func moved(to id: UUID) -> Transcript {
        Transcript(
            schemaVersion: schemaVersion, recordingId: id, engine: engine, model: model, localeIdentifier: localeIdentifier,
            completedAt: completedAt, segments: segments, speakerNames: speakerNames, speakerNamesModifiedAt: speakerNamesModifiedAt,
            provenance: provenance.map {
                TranscriptProvenance(
                    importedFrom: $0.importedFrom, originalEngine: $0.originalEngine, originalModel: $0.originalModel, quality: $0.quality,
                    importBatchID: nil, importedAt: $0.importedAt, sourceKey: $0.sourceKey
                )
            },
            speakerFixups: speakerFixups, audioLayout: audioLayout, isLivePreview: isLivePreview
        )
    }
}
