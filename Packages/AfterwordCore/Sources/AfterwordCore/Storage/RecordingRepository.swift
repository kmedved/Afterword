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

    public func isReadyForTranscription(engineID: String) -> Bool {
        manifest.isLive && audioURL != nil && transcriptsByEngine[engineID] == nil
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
        if fm.fileExists(atPath: destinationAudioURL.path) {
            let existingDigest = try? AudioDigest.sha256Hex(fileURL: destinationAudioURL)
            if existingDigest != actualDigest {
                try fm.removeItem(at: destinationAudioURL)
                try fm.copyItem(at: audioSourceURL, to: destinationAudioURL)
            }
        } else {
            try fm.copyItem(at: audioSourceURL, to: destinationAudioURL)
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
    public func saveTranscript(_ transcript: Transcript, allowTrashed: Bool = false) throws {
        guard let manifest = try loadManifest(for: transcript.recordingId) else {
            throw RecordingRepositoryError.recordingNotFound(transcript.recordingId)
        }
        guard !manifest.isTombstoned, (manifest.isLive || (allowTrashed && manifest.isTrashed)) else {
            throw RecordingRepositoryError.recordingNotLive(transcript.recordingId)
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

    @discardableResult
    public func updateTitle(id: UUID, title: String?, modifiedAt: Date? = nil) throws -> RecordingManifest {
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
    @discardableResult
    public func purgeToTombstone(id: UUID, at date: Date = Date()) throws -> RecordingManifest {
        guard let manifest = try loadManifest(for: id) else {
            throw RecordingRepositoryError.recordingNotFound(id)
        }
        let fm = FileManager.default
        if manifest.hasSafeAudioFilename {
            let audioURL = layout.audioURL(for: id, filename: manifest.audioFilename)
            if fm.fileExists(atPath: audioURL.path) {
                try fm.removeItem(at: audioURL)
            }
        }
        let transcriptsDir = layout.transcriptsDirectoryURL(for: id)
        if fm.fileExists(atPath: transcriptsDir.path) {
            try fm.removeItem(at: transcriptsDir)
        }

        let tombstone = manifest.strippedTombstone(deletedAt: manifest.deletedAt ?? date)
        let data = try AfterwordJSONCoding.makeEncoder().encode(tombstone)
        try data.write(to: layout.manifestURL(for: id), options: [.atomic])
        return tombstone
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
