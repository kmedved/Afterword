import Foundation

public struct StoredRecording: Sendable, Equatable, Identifiable {
    public var manifest: RecordingManifest
    public var audioURL: URL?
    public fileprivate(set) var transcriptsByEngine: [String: Transcript] = [:]
    /// AI summaries made on demand, one per preset.
    public fileprivate(set) var summaries: [SummaryPreset: RecordingSummary] = [:]
    /// The transcripts and summaries, ready to search (`FileRecordingRepository` builds it as it reads them).
    fileprivate(set) var searchText: SearchText?

    public var id: UUID { manifest.id }
    public var hasLocalAudio: Bool { audioURL != nil }

    public func preferredTranscript(preferredEngineID: String? = nil) -> Transcript? {
        // A call's transcripts that tell who spoke come before one of both sides mixed (its live preview).
        let perChannel = transcriptsByEngine.filter { $0.value.audioLayout != nil }
        let candidates = perChannel.isEmpty ? transcriptsByEngine : perChannel
        return preferredEngineID.flatMap { candidates[$0] }
            ?? candidates.values.min { ($1.completedAt, $0.engine) < ($0.completedAt, $1.engine) }
    }

    /// Whether a transcript's text, a speaker's name (as diarized or as renamed), or any cached/synced summary
    /// contains `needle`.
    public func contentContains(_ needle: SearchText) -> Bool {
        (searchText ?? SearchText(
            transcriptsByEngine.values,
            summaries: SummaryPreset.allCases.compactMap { summaries[$0] }
        )).contains(needle)
    }

    /// Whether a transcript's text or a speaker's name (as diarized or as renamed) contains `needle`.
    public func transcriptsContain(_ needle: SearchText) -> Bool {
        SearchText(transcriptsByEngine.values).contains(needle)
    }

    /// Whether any cached/synced summary contains `needle`.
    public func summariesContain(_ needle: SearchText) -> Bool {
        SearchText(SummaryPreset.allCases.compactMap { summaries[$0]?.text }.joined(separator: "\n")).contains(needle)
    }

    /// Live, has local audio, and either has no transcript from `engineID` yet or (when `preferredModel` is
    /// given) only one from a lower-quality model, so a hub Mac upgrades e.g. an iPhone Compact transcript. A call whose
    /// two sides were transcribed mixed (its live preview) still needs one that tells who spoke, from any model.
    public func isReadyForTranscription(engineID: String, preferredModel: String? = nil) -> Bool {
        guard manifest.isLive, audioURL != nil else { return false }
        guard let existing = transcriptsByEngine[engineID] else { return true }
        if manifest.isCall, existing.audioLayout == nil { return true }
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
/// Actor-serialized so transcript writes can never race with trash/purge operations, and locked per recording because
/// the importer is another process with a repository of its own (`withRecordingLock`).
public actor FileRecordingRepository {
    public nonisolated let layout: RecordingStoreLayout
    /// Each recording as last read, reused until something in its folders changes. Every write here (and in the
    /// importer and a second copy of the app) renames a finished file into place, which moves the folder's date.
    private var cache: [UUID: (stamp: FolderStamp, recording: StoredRecording)] = [:]

    public init(rootURL: URL) {
        self.layout = RecordingStoreLayout(rootURL: rootURL)
    }

    // MARK: - Reading

    public func loadRecording(id: UUID) throws -> StoredRecording? {
        let stamp = FolderStamp(id, layout)
        if let hit = cache[id], hit.stamp == stamp { return hit.recording }
        let recording = try Self.read(id, layout)
        cache[id] = recording.map { (stamp, $0) }
        return recording
    }

    /// Current manifest state for `id` (nil when absent), including trashed and tombstoned manifests.
    public func manifestState(id: UUID) throws -> RecordingManifest? {
        try loadRecording(id: id)?.manifest
    }

    public func listRecordings(includeTrashed: Bool = false, includeTombstones: Bool = false) throws -> [StoredRecording] {
        let folder = layout.recordingsDirectoryURL.path
        // No folder is an empty library. One that can't be read is an error, never an empty library.
        guard FileManager.default.fileExists(atPath: folder) else { return [] }
        let ids = try FileManager.default.contentsOfDirectory(atPath: folder).compactMap(UUID.init(uuidString:))
        let stale = ids.compactMap { id -> (UUID, FolderStamp)? in
            let stamp = FolderStamp(id, layout)
            return cache[id]?.stamp == stamp ? nil : (id, stamp)
        }
        // A first load decodes the whole library: use every core.
        let read = stale.concurrentMap { [layout] in try? Self.read($0.0, layout) }
        for ((id, stamp), recording) in zip(stale, read) {
            cache[id] = recording.flatMap { $0 }.map { (stamp, $0) }
        }
        let present = Set(ids)
        cache = cache.filter { present.contains($0.key) }
        return cache.values.map(\.recording)
            .filter { (includeTombstones || !$0.manifest.isTombstoned) && (includeTrashed || !$0.manifest.isTrashed) }
            .sorted { ($1.manifest.createdAt, $0.id.uuidString) < ($0.manifest.createdAt, $1.id.uuidString) }
    }

    public func expiredTrashedRecordings(
        retentionInterval: TimeInterval = 30 * 24 * 60 * 60,
        now: Date = Date()
    ) throws -> [StoredRecording] {
        let cutoff = now.addingTimeInterval(-retentionInterval)
        return try listRecordings(includeTrashed: true).filter { ($0.manifest.trashedAt ?? now) < cutoff }
    }

    // MARK: - Audio

    public func saveRecording(manifest: RecordingManifest, audioSourceURL: URL) throws -> StoredRecording {
        try withRecordingLock(manifest.id) {
            if try manifestOnDisk(manifest.id)?.isTombstoned == true {
                throw RecordingRepositoryError.recordingNotLive(manifest.id)
            }
            return try store(manifest, audioSourceURL: audioSourceURL)
        }
    }

    /// Commits a new imported recording without ever replacing an existing one: unlike `saveRecording`, any
    /// manifest already at this ID (live, trashed, or tombstoned) is refused, so a re-run or a late resume can
    /// never revive a recording the user trashed or deleted.
    public func saveNewImportedRecording(manifest: RecordingManifest, audioSourceURL: URL) throws -> StoredRecording {
        try withRecordingLock(manifest.id) {
            if let existing = try manifestOnDisk(manifest.id) {
                throw existing.isLive
                    ? RecordingRepositoryError.recordingAlreadyExists(manifest.id)
                    : RecordingRepositoryError.recordingNotLive(manifest.id)
            }
            return try store(manifest, audioSourceURL: audioSourceURL)
        }
    }

    private func store(_ manifest: RecordingManifest, audioSourceURL: URL) throws -> StoredRecording {
        try storeAudio(for: manifest, from: audioSourceURL)
        try writeManifest(manifest)
        return try loadRecording(id: manifest.id)!
    }

    /// Attaches verified local audio to an existing recording in one actor turn, without rewriting its manifest,
    /// so a rename or trash made while the audio was downloading is never overwritten. Trashed recordings keep
    /// their `trashedAt`; tombstones are refused.
    @discardableResult
    public func attachLocalAudio(id: UUID, audioSourceURL: URL) throws -> StoredRecording {
        try withRecordingLock(id) {
            try storeAudio(for: undeletedManifest(id), from: audioSourceURL)
            return try loadRecording(id: id)!
        }
    }

    /// Hashes the audio already on disk for `id` and, if it is missing or doesn't match the manifest's SHA-256,
    /// replaces it from `candidateSourceURL` (whose digest must match the manifest). Returns the stored
    /// recording and whether a repair happened. Never touches the manifest; tombstones are refused.
    public func verifyOrRepairLocalAudio(id: UUID, candidateSourceURL: URL) throws -> (stored: StoredRecording, repaired: Bool) {
        let manifest = try undeletedManifest(id)
        if manifest.hasSafeAudioFilename,
           (try? Self.verify(layout.audioURL(for: id, filename: manifest.audioFilename), against: manifest)) != nil {
            return (try loadRecording(id: id)!, false)
        }
        return (try attachLocalAudio(id: id, audioSourceURL: candidateSourceURL), true)
    }

    /// Evicts the cached audio file while retaining the manifest and transcripts.
    public func removeLocalAudio(id: UUID) throws {
        guard let manifest = try manifestState(id: id) else { throw RecordingRepositoryError.recordingNotFound(id) }
        guard !manifest.isTombstoned else { return }
        guard manifest.hasSafeAudioFilename else {
            throw RecordingRepositoryError.unsafeAudioFilename(manifest.audioFilename)
        }
        // Unlink only the file at this path, even if an unexpected directory is present.
        if unlink(layout.audioURL(for: id, filename: manifest.audioFilename).path) != 0, errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Copies `source` in under its manifest's name, unless the same bytes are already there. Checks the source
    /// before, and the bytes actually on disk after (a Watch receipt may follow).
    private func storeAudio(for manifest: RecordingManifest, from source: URL) throws {
        guard manifest.hasSafeAudioFilename else {
            throw RecordingRepositoryError.unsafeAudioFilename(manifest.audioFilename)
        }
        guard AudioDigest.isValidSHA256Hex(manifest.audioSHA256) else {
            throw RecordingRepositoryError.invalidAudioDigest(manifest.audioSHA256)
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { throw RecordingRepositoryError.sourceAudioMissing(source) }
        try Self.verify(source, against: manifest)

        let destination = layout.audioURL(for: manifest.id, filename: manifest.audioFilename)
        if (try? Self.verify(destination, against: manifest)) != nil { return }
        try fm.createDirectory(at: layout.recordingDirectoryURL(for: manifest.id), withIntermediateDirectories: true)
        // Copied next to the destination and renamed into place, so readers never see a partial file.
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try fm.copyItem(at: source, to: temporary)
            try Self.verify(temporary, against: manifest)
            guard rename(temporary.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    private static func verify(_ audio: URL, against manifest: RecordingManifest) throws {
        let size = try fileByteCount(at: audio)
        guard size > 0 else { throw RecordingRepositoryError.emptyAudioFile }
        guard size == manifest.audioByteCount else {
            throw RecordingRepositoryError.audioSizeMismatch(expected: manifest.audioByteCount, actual: size)
        }
        let digest = try AudioDigest.sha256Hex(fileURL: audio)
        guard digest == manifest.audioSHA256 else {
            throw RecordingRepositoryError.audioDigestMismatch(expected: manifest.audioSHA256, actual: digest)
        }
    }

    // MARK: - Transcripts

    /// Saves a transcript for an existing recording. Throws if the recording is missing or
    /// tombstoned (or trashed unless `allowTrashed == true` for incoming sync payloads) so late
    /// completions can never recreate deleted recordings.
    ///
    /// `rejectLowerQualityModel` (for automatic work) refuses to replace a transcript made by a higher-quality
    /// model of the same engine (or one of a call that tells who spoke, by one that doesn't), checked in the same actor
    /// turn as the write.
    /// Returns true on the first saved transcript for this recording.
    @discardableResult
    public func saveTranscript(
        _ transcript: Transcript,
        allowTrashed: Bool = false,
        rejectLowerQualityModel: Bool = false
    ) throws -> Bool {
        try withRecordingLock(transcript.recordingId) {
            guard let stored = try loadRecording(id: transcript.recordingId) else {
                throw RecordingRepositoryError.recordingNotFound(transcript.recordingId)
            }
            guard stored.manifest.isLive || (allowTrashed && stored.manifest.isTrashed) else {
                throw RecordingRepositoryError.recordingNotLive(transcript.recordingId)
            }
            if rejectLowerQualityModel,
               let existing = stored.transcriptsByEngine[transcript.engine],
               TranscriptModelQuality.isLower(transcript.grade, than: existing.grade, engine: transcript.engine) {
                throw RecordingRepositoryError.lowerQualityTranscript(existingModel: existing.model, newModel: transcript.model)
            }
            try writeTranscript(transcript)
            return stored.transcriptsByEngine.isEmpty
        }
    }

    /// Applies a transcript fetched from another device in one actor turn: the stronger model (then the newer
    /// `completedAt`) wins, and speaker names merge per speaker. A local edit saved concurrently can't be
    /// clobbered between the comparison and the write. `needsUpload` is true when the stored result differs from
    /// the incoming copy (the server should converge on it).
    public func mergeRemoteTranscript(_ incoming: Transcript) throws -> (stored: Transcript, needsUpload: Bool) {
        try withRecordingLock(incoming.recordingId) {
            _ = try undeletedManifest(incoming.recordingId)
            guard let existing = try loadRecording(id: incoming.recordingId)?.transcriptsByEngine[incoming.engine] else {
                try writeTranscript(incoming)
                return (incoming, false)
            }
            if TranscriptModelQuality.prefersLocal(
                localModel: existing.grade, localCompletedAt: existing.completedAt,
                remoteModel: incoming.grade, remoteCompletedAt: incoming.completedAt,
                engine: incoming.engine
            ) {
                let merged = existing.mergingSpeakerNames(from: incoming)
                if merged != existing { try writeTranscript(merged) }
                return (merged, true)
            }
            let merged = incoming.mergingSpeakerNames(from: existing)
            try writeTranscript(merged)
            return (merged, merged != incoming)
        }
    }

    // MARK: - Summaries

    /// Saves a summary made on this device. Only for a live recording: never one in Trash or deleted, so a summary
    /// that finishes after a delete can't bring anything back.
    public func saveSummary(_ summary: RecordingSummary) throws {
        try withRecordingLock(summary.recordingId) {
            guard try undeletedManifest(summary.recordingId).isLive else {
                throw RecordingRepositoryError.recordingNotLive(summary.recordingId)
            }
            try write(summary, to: layout.summaryURL(for: summary.recordingId, preset: summary.preset))
        }
    }

    /// Applies a summary fetched from another device in one actor turn: the newer one wins (ties broken by content,
    /// so two devices always agree). Kept for a recording in Trash, which can be restored; refused once it's deleted.
    /// `needsUpload` is true when this device's copy won and the server should converge on it.
    public func mergeRemoteSummary(_ incoming: RecordingSummary) throws -> (stored: RecordingSummary, needsUpload: Bool) {
        try withRecordingLock(incoming.recordingId) {
            _ = try undeletedManifest(incoming.recordingId)
            if let existing = try loadRecording(id: incoming.recordingId)?.summaries[incoming.preset] {
                if existing == incoming { return (existing, false) }
                let order = { (summary: RecordingSummary) in (summary.generatedAt, summary.sourceHash, summary.text) }
                if order(existing) > order(incoming) { return (existing, true) }
            }
            try write(incoming, to: layout.summaryURL(for: incoming.recordingId, preset: incoming.preset))
            return (incoming, false)
        }
    }

    private func writeTranscript(_ transcript: Transcript) throws {
        try write(transcript, to: layout.transcriptURL(for: transcript.recordingId, engineKey: transcript.engine))
    }

    // MARK: - Manifest edits

    /// Saves metadata-only recording (e.g. synced from CloudKit `Library` zone on iPhone before audio is downloaded).
    public func saveManifestOnly(_ manifest: RecordingManifest) throws {
        try withRecordingLock(manifest.id) {
            if try manifestOnDisk(manifest.id)?.isTombstoned == true, !manifest.isTombstoned {
                throw RecordingRepositoryError.recordingNotLive(manifest.id)
            }
            try writeManifest(manifest)
        }
    }

    /// Merges a server manifest into the local one (or stores it if there is none) in one actor turn, so a
    /// local rename/trash can't land between the read and the write and be overwritten. Purges to a tombstone
    /// when the merge result is tombstoned. `becameRemoved` is true when a live recording left the library or a
    /// recording in Trash was permanently deleted (either way, playback and queued work must stop).
    public func mergeRemoteManifest(_ serverManifest: RecordingManifest) throws -> (merged: RecordingManifest, becameRemoved: Bool) {
        try withRecordingLock(serverManifest.id) {
            guard let local = try manifestOnDisk(serverManifest.id) else {
                try writeManifest(serverManifest)
                return (serverManifest, false)
            }
            let merged = RecordingManifest.merge(local: local, server: serverManifest)
            let becameRemoved = (local.isLive && !merged.isLive) || (!local.isTombstoned && merged.isTombstoned)
            if merged.isTombstoned {
                return (try purge(local, at: merged.deletedAt ?? Date()), becameRemoved)
            }
            try writeManifest(merged)
            return (merged, becameRemoved)
        }
    }

    @discardableResult
    public func updateTitle(
        id: UUID, title: String?, modifiedAt: Date = Date(), requireLive: Bool = false
    ) throws -> RecordingManifest {
        try updateManifest(id: id) {
            if requireLive {
                try Task.checkCancellation()
                guard $0.isLive else { throw RecordingRepositoryError.recordingNotLive(id) }
            }
            return $0.withTitle(title, modifiedAt: modifiedAt)
        }
    }

    /// Sets an auto-generated title atomically only if the recording is still live AND still has no title and no prior
    /// title edit (`titleModifiedAt == nil`). Refuses trashed/tombstoned recordings (`recordingNotLive`), and returns
    /// `nil` without writing if the user manually renamed or cleared the title in the meantime.
    @discardableResult
    public func setAutoTitleIfUnset(id: UUID, title: String) throws -> RecordingManifest? {
        try Task.checkCancellation()
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return try withRecordingLock(id) {
            let manifest = try undeletedManifest(id)
            guard manifest.isLive else {
                throw RecordingRepositoryError.recordingNotLive(id)
            }
            guard manifest.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                  manifest.titleModifiedAt == nil else {
                return nil
            }
            // Use an untimestamped title so the existing CloudKit merge prefers any user rename or clear.
            let updated = manifest.withTitle(cleaned)
            try writeManifest(updated)
            return updated
        }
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

    /// Trashing a deleted recording changes nothing (and isn't an error).
    @discardableResult
    public func trashRecording(id: UUID, at date: Date = Date()) throws -> RecordingManifest {
        do {
            return try updateManifest(id: id) { $0.withTrashedAt($0.trashedAt ?? date, modifiedAt: date) }
        } catch RecordingRepositoryError.recordingNotLive {
            return try manifestOnDisk(id)!
        }
    }

    @discardableResult
    public func restoreRecording(id: UUID, at date: Date = Date()) throws -> RecordingManifest {
        try updateManifest(id: id) { $0.withTrashedAt(nil, modifiedAt: date) }
    }

    /// Permanently purges audio and transcripts while retaining a stripped tombstone manifest
    /// so stale uploads or late transcripts cannot resurrect the UUID.
    ///
    /// The tombstone is written first, so a crash before the files go leaves a fenced UUID, never a live
    /// manifest without its audio. Leftover files are never served (a tombstone has no audio URL), and
    /// any later purge of the same ID removes everything in its folder but the manifest: audio, transcripts and
    /// summaries alike.
    @discardableResult
    public func purgeToTombstone(id: UUID, at date: Date = Date()) throws -> RecordingManifest {
        try withRecordingLock(id) {
            guard let manifest = try manifestOnDisk(id) else { throw RecordingRepositoryError.recordingNotFound(id) }
            return try purge(manifest, at: date)
        }
    }

    private func purge(_ manifest: RecordingManifest, at date: Date) throws -> RecordingManifest {
        let tombstone = manifest.strippedTombstone(deletedAt: manifest.deletedAt ?? date)
        try writeManifest(tombstone)
        let fm = FileManager.default
        let entries = try fm.contentsOfDirectory(at: layout.recordingDirectoryURL(for: manifest.id), includingPropertiesForKeys: nil)
        for entry in entries where entry.lastPathComponent != RecordingStoreLayout.manifestFilename {
            try fm.removeItem(at: entry)
        }
        return tombstone
    }

    private func updateManifest(id: UUID, _ transform: (RecordingManifest) throws -> RecordingManifest) throws -> RecordingManifest {
        try withRecordingLock(id) {
            let manifest = try undeletedManifest(id)
            let updated = try transform(manifest)
            if updated != manifest { try writeManifest(updated) }
            return updated
        }
    }

    private func undeletedManifest(_ id: UUID) throws -> RecordingManifest {
        guard let manifest = try manifestOnDisk(id) else { throw RecordingRepositoryError.recordingNotFound(id) }
        guard !manifest.isTombstoned else { throw RecordingRepositoryError.recordingNotLive(id) }
        return manifest
    }

    /// Runs `body`, which reads this recording's manifest and then writes, while no other process can write in between:
    /// without it, the importer's edit of a live manifest could land on top of the tombstone the app just wrote and
    /// bring a deleted recording back. Never nested, as a second claim would wait for the first.
    private func withRecordingLock<T>(_ id: UUID, _ body: () throws -> T) throws -> T {
        let url = layout.recordingLockURL(for: id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard case .held(let lock) = ExclusiveFileLock.claim(url, waiting: true) else {
            // Not a `RecordingRepositoryError`: sync drops what one of those refuses, and tries this again.
            throw CocoaError(.fileLocking, userInfo: [NSFilePathErrorKey: url.path])
        }
        return try withExtendedLifetime(lock, body)
    }

    // MARK: - Files

    private func writeManifest(_ manifest: RecordingManifest) throws {
        try write(manifest, to: layout.manifestURL(for: manifest.id))
    }

    private func write(_ value: some Encodable, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AfterwordJSONCoding.makeEncoder().encode(value).write(to: url, options: .atomic)
    }

    /// The manifest as it is on disk now, whatever `cache` holds: what a write under the lock starts from.
    private func manifestOnDisk(_ id: UUID) throws -> RecordingManifest? {
        try Self.readManifest(id, layout)
    }

    private static func readManifest(_ id: UUID, _ layout: RecordingStoreLayout) throws -> RecordingManifest? {
        let url = layout.manifestURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let manifest = try AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: Data(contentsOf: url))
        guard manifest.id == id else {
            throw RecordingRepositoryError.recordingIDMismatch(expected: id, actual: manifest.id)
        }
        return manifest
    }

    private static func read(_ id: UUID, _ layout: RecordingStoreLayout) throws -> StoredRecording? {
        guard let manifest = try readManifest(id, layout) else { return nil }
        let fm = FileManager.default
        let decoder = AfterwordJSONCoding.makeDecoder()
        var recording = StoredRecording(manifest: manifest)
        // A crash between writing the tombstone and removing its children can leave files behind.
        guard !manifest.isTombstoned else { return recording }
        // An unreadable or foreign transcript file never hides the recording.
        for file in (try? fm.contentsOfDirectory(at: layout.transcriptsDirectoryURL(for: id), includingPropertiesForKeys: nil)) ?? []
        where file.pathExtension.lowercased() == "json" && !file.lastPathComponent.hasPrefix(".") {
            if let transcript = try? decoder.decode(Transcript.self, from: Data(contentsOf: file)), transcript.recordingId == id {
                recording.transcriptsByEngine[transcript.engine] = transcript
            }
        }
        for file in (try? fm.contentsOfDirectory(at: layout.summariesDirectoryURL(for: id), includingPropertiesForKeys: nil)) ?? []
        where file.pathExtension.lowercased() == "json" && !file.lastPathComponent.hasPrefix(".") {
            if let summary = try? decoder.decode(RecordingSummary.self, from: Data(contentsOf: file)), summary.recordingId == id {
                recording.summaries[summary.preset] = summary
            }
        }
        // In one order, so a recording read again without a change is equal to the last read.
        recording.searchText = SearchText(
            recording.transcriptsByEngine.sorted { $0.key < $1.key }.map(\.value),
            summaries: SummaryPreset.allCases.compactMap { recording.summaries[$0] }
        )
        let audio = layout.audioURL(for: id, filename: manifest.audioFilename)
        if manifest.hasSafeAudioFilename, manifest.audioByteCount > 0,
           (try? fileByteCount(at: audio)) == manifest.audioByteCount {
            recording.audioURL = audio
        }
        return recording
    }

    private static func fileByteCount(at url: URL) throws -> Int64 {
        Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
}

/// When a recording's folder and its transcripts and summaries folders last changed.
private struct FolderStamp: Equatable {
    private let times: [Int]

    init(_ id: UUID, _ layout: RecordingStoreLayout) {
        times = [
            layout.recordingDirectoryURL(for: id), layout.transcriptsDirectoryURL(for: id), layout.summariesDirectoryURL(for: id),
        ].flatMap { url -> [Int] in
            var info = stat()
            guard stat(url.path, &info) == 0 else { return [0, 0] }
            return [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        }
    }
}

extension Array where Element: Sendable {
    /// `map` on every core, in order.
    func concurrentMap<T: Sendable>(_ transform: @Sendable (Element) -> T) -> [T] {
        let slots = UnsafeMutableBufferPointer<T?>.allocate(capacity: count)
        slots.initialize(repeating: nil)
        defer { slots.deinitialize(); slots.deallocate() }
        nonisolated(unsafe) let out = slots
        DispatchQueue.concurrentPerform(iterations: count) { out[$0] = transform(self[$0]) }
        return slots.map { $0! }
    }
}
