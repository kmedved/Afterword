import Darwin
import Foundation

public struct StoredRecording: Sendable, Equatable, Identifiable {
    public let manifest: RecordingManifest
    public let audioURL: URL?
    public let transcriptsByEngine: [String: Transcript]
    public let malformedTranscriptFiles: [String]

    public var id: UUID { manifest.id }

    public init(
        manifest: RecordingManifest,
        audioURL: URL?,
        transcriptsByEngine: [String: Transcript] = [:],
        malformedTranscriptFiles: [String] = []
    ) {
        self.manifest = manifest
        self.audioURL = audioURL
        self.transcriptsByEngine = transcriptsByEngine
        self.malformedTranscriptFiles = malformedTranscriptFiles
    }

    public var hasLocalAudio: Bool {
        audioURL != nil
    }

    public func preferredTranscript(preferredEngineID: String? = nil) -> Transcript? {
        if let preferredEngineID, let exact = transcriptsByEngine[preferredEngineID] {
            return exact
        }
        return transcriptsByEngine.values.sorted { lhs, rhs in
            if lhs.completedAt != rhs.completedAt {
                return lhs.completedAt > rhs.completedAt
            }
            return lhs.engine < rhs.engine
        }.first
    }

    /// Live, has local audio, and either has no transcript from `engineID` yet or (when `preferredModel` is
    /// given) only one from a lower-quality model, so a hub Mac upgrades e.g. an iPhone Compact transcript.
    public func isReadyForTranscription(engineID: String, preferredModel: String? = nil) -> Bool {
        guard manifest.isLive, audioURL != nil else { return false }
        guard let existing = transcriptsByEngine[engineID] else { return true }
        guard let preferredModel else { return false }
        return TranscriptModelQuality.isLower(existing.model, than: preferredModel, engine: engineID)
    }
}

public enum RecordingRepositoryError: Error, Sendable, Equatable {
    case unsafeAudioFilename(String)
    case invalidAudioDigest(String)
    case recordingIDMismatch(expected: UUID, actual: UUID)
    case audioSizeMismatch(expected: Int64, actual: Int64)
    case audioDigestMismatch(expected: String, actual: String)
    case emptyAudioFile
    case sourceAudioMissing(URL)
    case recordingNotFound(UUID)
    case recordingNotLive(UUID)
    /// An automatic save would have replaced a transcript from a higher-quality model of the same engine.
    case lowerQualityTranscript(existingModel: String?, newModel: String?)
    /// An import tried to create a recording whose ID is already in the library.
    case recordingAlreadyExists(UUID)
}

/// Local-first per-device recording store.
/// Each device renders its UI from this local store; CloudKit syncs records into and out of it.
/// Actor-serialized so transcript writes can never race with trash/purge operations.
public actor FileRecordingRepository {
    public nonisolated let layout: RecordingStoreLayout

    public init(rootURL: URL) {
        self.layout = RecordingStoreLayout(rootURL: rootURL)
    }

    public func saveRecording(
        manifest: RecordingManifest,
        audioSourceURL: URL
    ) throws -> StoredRecording {
        guard manifest.hasSafeAudioFilename else {
            throw RecordingRepositoryError.unsafeAudioFilename(manifest.audioFilename)
        }
        guard AudioDigest.isValidSHA256Hex(manifest.audioSHA256) else {
            throw RecordingRepositoryError.invalidAudioDigest(manifest.audioSHA256)
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: audioSourceURL.path) else {
            throw RecordingRepositoryError.sourceAudioMissing(audioSourceURL)
        }

        let actualSize = try Self.fileByteCount(at: audioSourceURL)
        guard actualSize > 0 else {
            throw RecordingRepositoryError.emptyAudioFile
        }
        guard manifest.audioByteCount > 0, actualSize == manifest.audioByteCount else {
            throw RecordingRepositoryError.audioSizeMismatch(
                expected: manifest.audioByteCount,
                actual: actualSize
            )
        }

        let actualDigest = try AudioDigest.sha256Hex(fileURL: audioSourceURL)
        guard actualDigest == manifest.audioSHA256 else {
            throw RecordingRepositoryError.audioDigestMismatch(
                expected: manifest.audioSHA256,
                actual: actualDigest
            )
        }

        if let existing = try loadManifest(for: manifest.id), existing.isTombstoned {
            throw RecordingRepositoryError.recordingNotLive(manifest.id)
        }

        let directoryURL = layout.recordingDirectoryURL(for: manifest.id)
        try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let destinationAudioURL = layout.audioURL(for: manifest.id, filename: manifest.audioFilename)
        if !fm.fileExists(atPath: destinationAudioURL.path)
            || (try? AudioDigest.sha256Hex(fileURL: destinationAudioURL)) != actualDigest {
            try Self.atomicallyReplace(destinationAudioURL, withCopyOf: audioSourceURL)
        }
        // Verify the bytes actually on disk before the manifest commits them (a receipt may follow).
        let storedDigest = try AudioDigest.sha256Hex(fileURL: destinationAudioURL)
        guard storedDigest == manifest.audioSHA256 else {
            try? fm.removeItem(at: destinationAudioURL)
            throw RecordingRepositoryError.audioDigestMismatch(expected: manifest.audioSHA256, actual: storedDigest)
        }

        let manifestData = try AfterwordJSONCoding.makeEncoder().encode(manifest)
        try manifestData.write(to: layout.manifestURL(for: manifest.id), options: [.atomic])

        let (transcripts, malformed) = loadTranscripts(for: manifest.id)
        return StoredRecording(
            manifest: manifest,
            audioURL: destinationAudioURL,
            transcriptsByEngine: transcripts,
            malformedTranscriptFiles: malformed
        )
    }

    /// Saves metadata-only recording (e.g. synced from CloudKit `Library` zone on iPhone before audio is downloaded).
    public func saveManifestOnly(_ manifest: RecordingManifest) throws {
        if let existing = try loadManifest(for: manifest.id), existing.isTombstoned && !manifest.isTombstoned {
            throw RecordingRepositoryError.recordingNotLive(manifest.id)
        }
        let directoryURL = layout.recordingDirectoryURL(for: manifest.id)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let data = try AfterwordJSONCoding.makeEncoder().encode(manifest)
        try data.write(to: layout.manifestURL(for: manifest.id), options: [.atomic])
    }

    /// Saves a transcript for an existing recording. Throws if the recording is missing or
    /// tombstoned (or trashed unless `allowTrashed == true` for incoming sync payloads) so late
    /// completions can never recreate deleted recordings.
    ///
    /// `rejectLowerQualityModel` (for automatic work) refuses to replace a transcript made by a higher-quality
    /// model of the same engine, checked in the same actor turn as the write.
    public func saveTranscript(
        _ transcript: Transcript,
        allowTrashed: Bool = false,
        rejectLowerQualityModel: Bool = false
    ) throws {
        guard let manifest = try loadManifest(for: transcript.recordingId) else {
            throw RecordingRepositoryError.recordingNotFound(transcript.recordingId)
        }
        guard !manifest.isTombstoned, (manifest.isLive || (allowTrashed && manifest.isTrashed)) else {
            throw RecordingRepositoryError.recordingNotLive(transcript.recordingId)
        }
        if rejectLowerQualityModel,
           let existing = loadTranscripts(for: transcript.recordingId).0[transcript.engine],
           TranscriptModelQuality.isLower(transcript.model, than: existing.model, engine: transcript.engine) {
            throw RecordingRepositoryError.lowerQualityTranscript(existingModel: existing.model, newModel: transcript.model)
        }

        let transcriptsDir = layout.transcriptsDirectoryURL(for: transcript.recordingId)
        try FileManager.default.createDirectory(at: transcriptsDir, withIntermediateDirectories: true)

        let data = try AfterwordJSONCoding.makeEncoder().encode(transcript)
        let url = layout.transcriptURL(for: transcript.recordingId, engineKey: transcript.engine)
        try data.write(to: url, options: [.atomic])
    }

    public func loadRecording(id: UUID) throws -> StoredRecording? {
        guard let manifest = try loadManifest(for: id) else {
            return nil
        }
        let audioURL = validatedLocalAudioURL(for: manifest)
        let (transcripts, malformed) = loadTranscripts(for: id)
        return StoredRecording(
            manifest: manifest,
            audioURL: audioURL,
            transcriptsByEngine: transcripts,
            malformedTranscriptFiles: malformed
        )
    }

    public func expiredTrashedRecordings(
        retentionInterval: TimeInterval = 30 * 24 * 60 * 60,
        now: Date = Date()
    ) throws -> [StoredRecording] {
        let cutoff = now.addingTimeInterval(-retentionInterval)
        return try listRecordings(includeTrashed: true).filter { recording in
            guard let trashedAt = recording.manifest.trashedAt else { return false }
            return trashedAt < cutoff
        }
    }

    /// Attaches verified local audio to an existing recording in one actor turn, without rewriting its manifest,
    /// so a rename or trash made while the audio was downloading is never overwritten. Trashed recordings keep
    /// their `trashedAt`; tombstones are refused.
    @discardableResult
    public func attachLocalAudio(id: UUID, audioSourceURL: URL) throws -> StoredRecording {
        guard let manifest = try loadManifest(for: id) else {
            throw RecordingRepositoryError.recordingNotFound(id)
        }
        guard !manifest.isTombstoned else {
            throw RecordingRepositoryError.recordingNotLive(id)
        }
        guard manifest.hasSafeAudioFilename else {
            throw RecordingRepositoryError.unsafeAudioFilename(manifest.audioFilename)
        }
        guard AudioDigest.isValidSHA256Hex(manifest.audioSHA256) else {
            throw RecordingRepositoryError.invalidAudioDigest(manifest.audioSHA256)
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: audioSourceURL.path) else {
            throw RecordingRepositoryError.sourceAudioMissing(audioSourceURL)
        }
        let actualSize = try Self.fileByteCount(at: audioSourceURL)
        guard actualSize > 0 else {
            throw RecordingRepositoryError.emptyAudioFile
        }
        guard actualSize == manifest.audioByteCount else {
            throw RecordingRepositoryError.audioSizeMismatch(expected: manifest.audioByteCount, actual: actualSize)
        }
        let actualDigest = try AudioDigest.sha256Hex(fileURL: audioSourceURL)
        guard actualDigest == manifest.audioSHA256 else {
            throw RecordingRepositoryError.audioDigestMismatch(expected: manifest.audioSHA256, actual: actualDigest)
        }

        try fm.createDirectory(at: layout.recordingDirectoryURL(for: id), withIntermediateDirectories: true)
        let destinationAudioURL = layout.audioURL(for: id, filename: manifest.audioFilename)
        if !fm.fileExists(atPath: destinationAudioURL.path)
            || (try? AudioDigest.sha256Hex(fileURL: destinationAudioURL)) != actualDigest {
            try Self.atomicallyReplace(destinationAudioURL, withCopyOf: audioSourceURL)
        }
        let storedDigest = try AudioDigest.sha256Hex(fileURL: destinationAudioURL)
        guard storedDigest == manifest.audioSHA256 else {
            throw RecordingRepositoryError.audioDigestMismatch(expected: manifest.audioSHA256, actual: storedDigest)
        }

        let (transcripts, malformed) = loadTranscripts(for: id)
        return StoredRecording(
            manifest: manifest,
            audioURL: destinationAudioURL,
            transcriptsByEngine: transcripts,
            malformedTranscriptFiles: malformed
        )
    }

    /// Applies a transcript fetched from another device in one actor turn: the stronger model (then the newer
    /// `completedAt`) wins, and speaker names merge per speaker. A local edit saved concurrently can't be
    /// clobbered between the comparison and the write. `needsUpload` is true when the stored result differs from
    /// the incoming copy (the server should converge on it).
    public func mergeRemoteTranscript(_ incoming: Transcript) throws -> (stored: Transcript, needsUpload: Bool) {
        guard let manifest = try loadManifest(for: incoming.recordingId) else {
            throw RecordingRepositoryError.recordingNotFound(incoming.recordingId)
        }
        guard !manifest.isTombstoned else {
            throw RecordingRepositoryError.recordingNotLive(incoming.recordingId)
        }
        let result: Transcript
        if let existing = loadTranscripts(for: incoming.recordingId).0[incoming.engine] {
            if TranscriptModelQuality.prefersLocal(
                localModel: existing.model, localCompletedAt: existing.completedAt,
                remoteModel: incoming.model, remoteCompletedAt: incoming.completedAt,
                engine: incoming.engine
            ) {
                result = existing.mergingSpeakerNames(from: incoming)
                if result != existing {
                    try writeTranscript(result)
                }
                return (result, true)
            }
            result = incoming.mergingSpeakerNames(from: existing)
        } else {
            result = incoming
        }
        try writeTranscript(result)
        return (result, result != incoming)
    }

    private func writeTranscript(_ transcript: Transcript) throws {
        let transcriptsDir = layout.transcriptsDirectoryURL(for: transcript.recordingId)
        try FileManager.default.createDirectory(at: transcriptsDir, withIntermediateDirectories: true)
        let data = try AfterwordJSONCoding.makeEncoder().encode(transcript)
        try data.write(to: layout.transcriptURL(for: transcript.recordingId, engineKey: transcript.engine), options: [.atomic])
    }

    /// Hashes the audio already on disk for `id` and, if it is missing or doesn't match the manifest's SHA-256,
    /// replaces it from `candidateSourceURL` (whose digest must match the manifest). Returns the stored
    /// recording and whether a repair happened. Never touches the manifest; tombstones are refused.
    public func verifyOrRepairLocalAudio(id: UUID, candidateSourceURL: URL) throws -> (stored: StoredRecording, repaired: Bool) {
        guard let manifest = try loadManifest(for: id) else {
            throw RecordingRepositoryError.recordingNotFound(id)
        }
        guard !manifest.isTombstoned else {
            throw RecordingRepositoryError.recordingNotLive(id)
        }
        guard manifest.hasSafeAudioFilename else {
            throw RecordingRepositoryError.unsafeAudioFilename(manifest.audioFilename)
        }
        let destinationAudioURL = layout.audioURL(for: id, filename: manifest.audioFilename)
        if FileManager.default.fileExists(atPath: destinationAudioURL.path),
           (try? AudioDigest.sha256Hex(fileURL: destinationAudioURL)) == manifest.audioSHA256,
           (try? Self.fileByteCount(at: destinationAudioURL)) == manifest.audioByteCount {
            let (transcripts, malformed) = loadTranscripts(for: id)
            return (
                StoredRecording(
                    manifest: manifest,
                    audioURL: destinationAudioURL,
                    transcriptsByEngine: transcripts,
                    malformedTranscriptFiles: malformed
                ),
                false
            )
        }
        // Missing or corrupt on disk: `attachLocalAudio` verifies the candidate and replaces it atomically.
        return (try attachLocalAudio(id: id, audioSourceURL: candidateSourceURL), true)
    }

    /// Copies `source` next to `destination` and renames it into place, so readers never see a partial file.
    private static func atomicallyReplace(_ destination: URL, withCopyOf source: URL) throws {
        let fm = FileManager.default
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        try fm.copyItem(at: source, to: temporary)
        do {
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try fm.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    /// Merges a server manifest into the local one (or stores it if there is none) in one actor turn, so a
    /// local rename/trash can't land between the read and the write and be overwritten. Purges to a tombstone
    /// when the merge result is tombstoned. `becameRemoved` is true when a live recording left the library or a
    /// recording in Trash was permanently deleted (either way, playback and queued work must stop).
    public func mergeRemoteManifest(_ serverManifest: RecordingManifest) throws -> (merged: RecordingManifest, becameRemoved: Bool) {
        guard let local = try loadManifest(for: serverManifest.id) else {
            if serverManifest.isTombstoned {
                let directoryURL = layout.recordingDirectoryURL(for: serverManifest.id)
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            }
            try writeManifest(serverManifest)
            return (serverManifest, false)
        }
        let merged = RecordingManifest.merge(local: local, server: serverManifest)
        let becameRemoved = (local.isLive && !merged.isLive) || (!local.isTombstoned && merged.isTombstoned)
        if merged.isTombstoned {
            let tombstone = try purgeToTombstone(id: merged.id, at: merged.deletedAt ?? Date())
            return (tombstone, becameRemoved)
        }
        try writeManifest(merged)
        return (merged, becameRemoved)
    }

    @discardableResult
    public func updateTitle(id: UUID, title: String?, modifiedAt: Date = Date()) throws -> RecordingManifest {
        guard let manifest = try loadManifest(for: id) else {
            throw RecordingRepositoryError.recordingNotFound(id)
        }
        guard !manifest.isTombstoned else {
            throw RecordingRepositoryError.recordingNotLive(id)
        }
        let updated = manifest.withTitle(title, modifiedAt: modifiedAt)
        let data = try AfterwordJSONCoding.makeEncoder().encode(updated)
        try data.write(to: layout.manifestURL(for: id), options: [.atomic])
        return updated
    }

    /// Replaces the recording's tags (one last-writer-wins set). Trashed recordings may be tagged; tombstones not.
    @discardableResult
    public func updateTags(id: UUID, tags: [String], modifiedAt: Date = Date()) throws -> RecordingManifest {
        try updateManifest(id: id) { $0.withTags(tags, modifiedAt: modifiedAt) }
    }

    /// Sets or clears the "Use for testing" mark.
    @discardableResult
    public func updateTesting(id: UUID, marked: Bool, modifiedAt: Date = Date()) throws -> RecordingManifest {
        try updateManifest(id: id) { $0.withTesting(marked, modifiedAt: modifiedAt) }
    }

    /// Records that duplicate copies from other sources were merged into this recording (grow-only).
    @discardableResult
    public func addOriginDonations(
        id: UUID,
        alsoIn: [RecordingOriginApp],
        alternateTitles: [AttributedTitle]
    ) throws -> RecordingManifest {
        try updateManifest(id: id) { $0.withOriginDonations(alsoIn: alsoIn, alternateTitles: alternateTitles) }
    }

    private func updateManifest(id: UUID, _ transform: (RecordingManifest) -> RecordingManifest) throws -> RecordingManifest {
        guard let manifest = try loadManifest(for: id) else {
            throw RecordingRepositoryError.recordingNotFound(id)
        }
        guard !manifest.isTombstoned else {
            throw RecordingRepositoryError.recordingNotLive(id)
        }
        let updated = transform(manifest)
        guard updated != manifest else { return manifest }
        try writeManifest(updated)
        return updated
    }

    /// Commits a new imported recording without ever replacing an existing one: unlike `saveRecording`, any
    /// manifest already at this ID (live, trashed, or tombstoned) is refused, so a re-run or a late resume can
    /// never revive a recording the user trashed or deleted.
    public func saveNewImportedRecording(
        manifest: RecordingManifest,
        audioSourceURL: URL
    ) throws -> StoredRecording {
        if let existing = try loadManifest(for: manifest.id) {
            throw existing.isLive
                ? RecordingRepositoryError.recordingAlreadyExists(manifest.id)
                : RecordingRepositoryError.recordingNotLive(manifest.id)
        }
        return try saveRecording(manifest: manifest, audioSourceURL: audioSourceURL)
    }

    /// Current manifest state for `id` (nil when absent), including trashed and tombstoned manifests.
    public func manifestState(id: UUID) throws -> RecordingManifest? {
        try loadManifest(for: id)
    }

    /// Evicts the cached audio file while retaining the manifest and transcripts.
    public func removeLocalAudio(id: UUID) throws {
        guard let manifest = try loadManifest(for: id) else {
            throw RecordingRepositoryError.recordingNotFound(id)
        }
        guard !manifest.isTombstoned else { return }
        guard manifest.hasSafeAudioFilename else {
            throw RecordingRepositoryError.unsafeAudioFilename(manifest.audioFilename)
        }

        let audioURL = layout.audioURL(for: id, filename: manifest.audioFilename)
        // Unlink only the file at this path, even if an unexpected directory is present.
        let error = audioURL.withUnsafeFileSystemRepresentation { path -> POSIXErrorCode? in
            guard let path else { return .EINVAL }
            guard unlink(path) != 0 else { return nil }
            return POSIXErrorCode(rawValue: errno) ?? .EIO
        }
        if let error, error != .ENOENT {
            throw POSIXError(error)
        }
    }

    public func listRecordings(includeTrashed: Bool = false, includeTombstones: Bool = false) throws -> [StoredRecording] {
        let fm = FileManager.default
        let baseURL = layout.recordingsDirectoryURL
        guard fm.fileExists(atPath: baseURL.path) else {
            return []
        }

        let entries = try fm.contentsOfDirectory(
            at: baseURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        var results: [StoredRecording] = []
        for entryURL in entries {
            guard let id = UUID(uuidString: entryURL.lastPathComponent) else {
                continue
            }
            guard let recording = try? loadRecording(id: id) else {
                continue
            }
            if recording.manifest.isTombstoned && !includeTombstones {
                continue
            }
            if recording.manifest.isTrashed && !includeTrashed {
                continue
            }
            results.append(recording)
        }

        return results.sorted { lhs, rhs in
            if lhs.manifest.createdAt != rhs.manifest.createdAt {
                return lhs.manifest.createdAt > rhs.manifest.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    @discardableResult
    public func trashRecording(id: UUID, at date: Date = Date()) throws -> RecordingManifest {
        guard let manifest = try loadManifest(for: id) else {
            throw RecordingRepositoryError.recordingNotFound(id)
        }
        guard !manifest.isTombstoned else {
            return manifest
        }
        let updated = manifest.withTrashedAt(manifest.trashedAt ?? date, modifiedAt: date)
        let data = try AfterwordJSONCoding.makeEncoder().encode(updated)
        try data.write(to: layout.manifestURL(for: id), options: [.atomic])
        return updated
    }

    @discardableResult
    public func restoreRecording(id: UUID, at date: Date = Date()) throws -> RecordingManifest {
        guard let manifest = try loadManifest(for: id) else {
            throw RecordingRepositoryError.recordingNotFound(id)
        }
        guard !manifest.isTombstoned else {
            throw RecordingRepositoryError.recordingNotLive(id)
        }
        let updated = manifest.withTrashedAt(nil, modifiedAt: date)
        let data = try AfterwordJSONCoding.makeEncoder().encode(updated)
        try data.write(to: layout.manifestURL(for: id), options: [.atomic])
        return updated
    }

    /// Permanently purges audio and transcripts while retaining a stripped tombstone manifest
    /// so stale uploads or late transcripts cannot resurrect the UUID.
    ///
    /// The tombstone is written first, so a crash before the files go leaves a fenced UUID, never a live
    /// manifest without its audio. Leftover files are never served (a tombstone has no audio URL), and
    /// any later purge of the same ID removes everything in its folder but the manifest.
    @discardableResult
    public func purgeToTombstone(id: UUID, at date: Date = Date()) throws -> RecordingManifest {
        guard let manifest = try loadManifest(for: id) else {
            throw RecordingRepositoryError.recordingNotFound(id)
        }
        let tombstone = manifest.strippedTombstone(deletedAt: manifest.deletedAt ?? date)
        let data = try AfterwordJSONCoding.makeEncoder().encode(tombstone)
        try data.write(to: layout.manifestURL(for: id), options: [.atomic])

        let fm = FileManager.default
        let entries = try fm.contentsOfDirectory(at: layout.recordingDirectoryURL(for: id), includingPropertiesForKeys: nil)
        for entry in entries where entry.lastPathComponent != RecordingStoreLayout.manifestFilename {
            try fm.removeItem(at: entry)
        }
        return tombstone
    }

    private func writeManifest(_ manifest: RecordingManifest) throws {
        let directoryURL = layout.recordingDirectoryURL(for: manifest.id)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let data = try AfterwordJSONCoding.makeEncoder().encode(manifest)
        try data.write(to: layout.manifestURL(for: manifest.id), options: [.atomic])
    }

    private func loadManifest(for id: UUID) throws -> RecordingManifest? {
        let url = layout.manifestURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let data = try Data(contentsOf: url)
        let manifest = try AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: data)
        guard manifest.id == id else {
            throw RecordingRepositoryError.recordingIDMismatch(expected: id, actual: manifest.id)
        }
        return manifest
    }

    private func validatedLocalAudioURL(for manifest: RecordingManifest) -> URL? {
        guard manifest.isLive || manifest.isTrashed, manifest.hasSafeAudioFilename else {
            return nil
        }
        let url = layout.audioURL(for: manifest.id, filename: manifest.audioFilename)
        guard FileManager.default.fileExists(atPath: url.path),
              let size = try? Self.fileByteCount(at: url),
              size > 0,
              size == manifest.audioByteCount else {
            return nil
        }
        return url
    }

    private func loadTranscripts(for id: UUID) -> ([String: Transcript], [String]) {
        let dir = layout.transcriptsDirectoryURL(for: id)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return ([:], [])
        }

        var transcripts: [String: Transcript] = [:]
        var malformed: [String] = []
        let decoder = AfterwordJSONCoding.makeDecoder()

        for fileURL in files where fileURL.pathExtension.lowercased() == "json" {
            do {
                let data = try Data(contentsOf: fileURL)
                let decoded = try decoder.decode(Transcript.self, from: data)
                guard decoded.recordingId == id else {
                    malformed.append(fileURL.lastPathComponent)
                    continue
                }
                transcripts[decoded.engine] = decoded
            } catch {
                malformed.append(fileURL.lastPathComponent)
            }
        }

        return (transcripts, malformed.sorted())
    }

    private static func fileByteCount(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }
}
