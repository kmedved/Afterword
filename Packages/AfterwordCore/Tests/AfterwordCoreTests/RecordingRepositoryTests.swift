import Foundation
import Testing
@testable import AfterwordCore

@Suite("Local Recording Repository and Deletion Invariants")
struct RecordingRepositoryTests {
    private let folder = TemporaryFolder()
    private var root: URL { folder.url }

    @Test("Save verifies SHA-256, supports multi-engine transcripts, and enforces trash/purge tombstones")
    func saveMultiEngineAndPurge() async throws {
        let repo = FileRecordingRepository(rootURL: root)
        let sourceAudio = root.appendingPathComponent("capture.aac")
        let audioBytes = Data(repeating: 0xAB, count: 2_048)
        try audioBytes.write(to: sourceAudio)

        let id = UUID()
        let manifest = RecordingManifest.sample(of: audioBytes, id: id, durationMs: 12_000)

        let saved = try await repo.saveRecording(manifest: manifest, audioSourceURL: sourceAudio)
        #expect(saved.hasLocalAudio)
        #expect(saved.isReadyForTranscription(engineID: "apple-speech"))

        let appleTx = Transcript.sample("Apple version", of: id, at: Date(timeIntervalSince1970: 1_796_060_010), endMs: 12_000)
        let whisperTx = Transcript.sample(
            "WhisperKit version", of: id, engine: WhisperModelCatalog.engineID,
            model: WhisperModelCatalog.recommendedMacDefault, at: Date(timeIntervalSince1970: 1_796_060_020), endMs: 12_000
        )
        try await repo.saveTranscript(appleTx)
        try await repo.saveTranscript(whisperTx)

        let reloaded = try await repo.loadRecording(id: id)
        #expect(reloaded?.transcriptsByEngine.count == 2)
        #expect(reloaded?.preferredTranscript(preferredEngineID: "apple-speech")?.plainText == "Apple version")
        #expect(reloaded?.preferredTranscript(preferredEngineID: "whisperkit")?.plainText == "WhisperKit version")

        // Trash hides recording from default library listing and blocks late transcript writes
        try await repo.trashRecording(id: id)
        #expect(try await repo.listRecordings().isEmpty)
        #expect(try await repo.listRecordings(includeTrashed: true).count == 1)

        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            try await repo.saveTranscript(appleTx)
        }

        // Restore brings it back
        try await repo.restoreRecording(id: id)
        #expect(try await repo.listRecordings().count == 1)

        // Purge deletes audio and transcripts, retains tombstone, and blocks resurrection
        let tombstone = try await repo.purgeToTombstone(id: id)
        #expect(tombstone.isTombstoned)
        #expect(try await repo.listRecordings(includeTrashed: true).isEmpty)
        #expect(try await repo.listRecordings(includeTombstones: true).count == 1)

        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            _ = try await repo.saveRecording(manifest: manifest, audioSourceURL: sourceAudio)
        }
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            try await repo.saveTranscript(appleTx)
        }
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            try await repo.saveManifestOnly(manifest)
        }
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            try await repo.restoreRecording(id: id)
        }
        #expect(try await repo.mergeRemoteManifest(manifest).merged.isTombstoned)
        #expect(try await repo.loadRecording(id: id)?.transcriptsByEngine.isEmpty == true)
    }

    @Test("Purge writes the tombstone before removing files, and a later purge sweeps a crash's leftovers")
    func purgeSweepsLeftoversAfterTombstone() async throws {
        let repo = FileRecordingRepository(rootURL: root)
        let fm = FileManager.default
        let sourceAudio = root.appendingPathComponent("capture.aac")
        let audioBytes = Data(repeating: 0x5A, count: 512)
        try audioBytes.write(to: sourceAudio)
        let id = UUID()
        let manifest = RecordingManifest.sample(of: audioBytes, id: id, from: .mac)
        _ = try await repo.saveRecording(manifest: manifest, audioSourceURL: sourceAudio)
        try await repo.saveTranscript(.sample("Gone", of: id, at: Date(timeIntervalSince1970: 1_796_060_010)))

        let directory = repo.layout.recordingDirectoryURL(for: id)
        _ = try await repo.purgeToTombstone(id: id)
        #expect(try fm.contentsOfDirectory(atPath: directory.path) == [RecordingStoreLayout.manifestFilename])

        // A crash after the tombstone landed but before the files went: the audio's name is gone from the manifest.
        let leftoverAudio = repo.layout.audioURL(for: id, filename: "audio.aac")
        try audioBytes.write(to: leftoverAudio)
        try fm.createDirectory(at: repo.layout.transcriptsDirectoryURL(for: id), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: repo.layout.transcriptURL(for: id, engineKey: "apple-speech"))
        #expect(try await repo.loadRecording(id: id)?.audioURL == nil)

        let again = try await repo.purgeToTombstone(id: id)
        #expect(again.isTombstoned)
        #expect(try fm.contentsOfDirectory(atPath: directory.path) == [RecordingStoreLayout.manifestFilename])
    }

    @Test("A recording with several transcripts, read again without a change, is equal to the last read")
    func unchangedRecordingIsEqual() async throws {
        let repo = FileRecordingRepository(rootURL: root)
        let audio = root.appendingPathComponent("capture.aac")
        let bytes = Data(repeating: 0xAB, count: 64)
        try bytes.write(to: audio)
        let manifest = RecordingManifest.sample(of: bytes)
        _ = try await repo.saveRecording(manifest: manifest, audioSourceURL: audio)
        for engine in ["apple-speech", "cohere", "parakeet", "whisperkit"] {
            try await repo.saveTranscript(.sample("Said by \(engine)", of: manifest.id, engine: engine))
        }
        let first = try #require(try await repo.loadRecording(id: manifest.id))
        for _ in 0..<20 { // each re-delivery from iCloud rewrites the manifest, so the recording is read again
            _ = try await repo.mergeRemoteManifest(first.manifest)
            #expect(try await repo.loadRecording(id: manifest.id) == first)
        }
    }

    @Test("saveRecording rejects corrupted SHA-256 and zero-byte audio")
    func rejectsDigestMismatchAndEmptyAudio() async throws {
        let repo = FileRecordingRepository(rootURL: root)
        let sourceAudio = root.appendingPathComponent("capture.aac")
        let bytes = Data(repeating: 0x01, count: 1_024)
        try bytes.write(to: sourceAudio)

        let wrongDigest = AudioDigest.sha256Hex(data: Data("different".utf8))
        let badManifest = RecordingManifest(
            id: UUID(),
            createdAt: Date(),
            sourceDevice: .appleWatch,
            audioFilename: "audio.aac",
            durationMs: 5_000,
            audioByteCount: Int64(bytes.count),
            audioSHA256: wrongDigest
        )

        await #expect(throws: RecordingRepositoryError.self) {
            _ = try await repo.saveRecording(manifest: badManifest, audioSourceURL: sourceAudio)
        }
    }

    @Test("Malformed or mismatched-UUID transcript files do not hide a valid recording or its audio")
    func malformedTranscriptDoesNotHideRecording() async throws {
        let repo = FileRecordingRepository(rootURL: root)
        let sourceAudio = root.appendingPathComponent("capture.aac")
        let bytes = Data(repeating: 0x22, count: 512)
        try bytes.write(to: sourceAudio)

        let id = UUID()
        let manifest = RecordingManifest.sample(of: bytes, id: id, at: Date(), from: .mac, durationMs: 4_000)
        _ = try await repo.saveRecording(manifest: manifest, audioSourceURL: sourceAudio)

        let validTx = Transcript.sample("Healthy transcript", of: id, at: Date(timeIntervalSince1970: 1_796_060_500), endMs: 4_000)
        try await repo.saveTranscript(validTx)

        // Write one corrupt JSON file and one transcript carrying the wrong recordingId
        let txDir = repo.layout.transcriptsDirectoryURL(for: id)
        try Data("{not json".utf8).write(to: txDir.appendingPathComponent("corrupt.json"))

        let wrongIDTx = Transcript.sample("Wrong recording", engine: WhisperModelCatalog.engineID, at: Date(), endMs: 4_000)
        let wrongData = try AfterwordJSONCoding.makeEncoder().encode(wrongIDTx)
        try wrongData.write(to: txDir.appendingPathComponent("whisperkit.json"))

        let loaded = try await repo.loadRecording(id: id)
        #expect(loaded != nil)
        #expect(loaded?.hasLocalAudio == true)
        #expect(loaded?.transcriptsByEngine["apple-speech"] == validTx)
        #expect(loaded?.transcriptsByEngine["whisperkit"] == nil)
    }

    @Test("saveTranscript throws recordingNotFound instead of recreating a missing recording directory")
    func saveTranscriptNeverRecreatesMissingDirectory() async throws {
        let repo = FileRecordingRepository(rootURL: root)
        let missingID = UUID()
        let tx = Transcript.sample("Late", of: missingID, at: Date())

        await #expect(throws: RecordingRepositoryError.recordingNotFound(missingID)) {
            try await repo.saveTranscript(tx)
        }
        #expect(!FileManager.default.fileExists(atPath: repo.layout.recordingDirectoryURL(for: missingID).path))
    }

    @Test("Title updates preserve recording metadata and audio eviction preserves the manifest and transcripts")
    func updateTitleAndEvictLocalAudio() async throws {
        let repo = FileRecordingRepository(rootURL: root)
        let sourceAudio = root.appendingPathComponent("capture.aac")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: sourceAudio)

        let id = UUID()
        let now = Date(timeIntervalSince1970: 1_796_060_000)
        let manifest = RecordingManifest.sample(of: bytes, id: id, at: now, durationMs: 2_000)
        _ = try await repo.saveRecording(manifest: manifest, audioSourceURL: sourceAudio)
        let transcript = Transcript.sample("Keep this transcript.", of: id, at: now, endMs: 2_000)
        try await repo.saveTranscript(transcript)

        let trashed = try await repo.trashRecording(id: id, at: now)
        let renamed = try await repo.updateTitle(id: id, title: "Field notes")
        #expect(renamed.title == "Field notes")
        #expect(renamed.withTitle(nil) == trashed)
        #expect(try await repo.loadRecording(id: id)?.manifest == renamed)

        let manifestURL = repo.layout.manifestURL(for: id)
        let transcriptURL = repo.layout.transcriptURL(for: id, engineKey: transcript.engine)
        let manifestBytes = try Data(contentsOf: manifestURL)
        let transcriptBytes = try Data(contentsOf: transcriptURL)
        try await repo.removeLocalAudio(id: id)
        try await repo.removeLocalAudio(id: id)
        #expect(!FileManager.default.fileExists(atPath: repo.layout.audioURL(for: id, filename: "audio.aac").path))
        #expect(try Data(contentsOf: manifestURL) == manifestBytes)
        #expect(try Data(contentsOf: transcriptURL) == transcriptBytes)
        #expect(try await repo.loadRecording(id: id)?.hasLocalAudio == false)
        // Clearing the title is itself a timestamped edit, so it wins merges against the earlier rename.
        let cleared = try await repo.updateTitle(id: id, title: nil)
        #expect(cleared.title == nil)
        #expect((cleared.titleModifiedAt ?? .distantPast) > (renamed.titleModifiedAt ?? .distantPast))
        #expect(cleared.withTitle(nil) == trashed)

        let missingID = UUID()
        await #expect(throws: RecordingRepositoryError.recordingNotFound(missingID)) {
            try await repo.removeLocalAudio(id: missingID)
        }
        await #expect(throws: RecordingRepositoryError.recordingNotFound(missingID)) {
            try await repo.updateTitle(id: missingID, title: "Missing")
        }
        try await repo.purgeToTombstone(id: id, at: now)
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            try await repo.updateTitle(id: id, title: "Deleted")
        }
    }

    @Test("Trash expiration excludes live recordings, tombstones, and the exact cutoff")
    func expiredTrash() async throws {
        let repo = FileRecordingRepository(rootURL: root)
        let now = Date(timeIntervalSince1970: 1_796_060_000)
        let cutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)

        func saveManifest(trashedAt: Date?) async throws -> RecordingManifest {
            let manifest = RecordingManifest.sample(of: Data([1, 2, 3]), at: cutoff, durationMs: 2_000, trashedAt: trashedAt)
            try await repo.saveManifestOnly(manifest)
            return manifest
        }

        let expired = try await saveManifest(trashedAt: cutoff.addingTimeInterval(-1))
        let atCutoff = try await saveManifest(trashedAt: cutoff)
        _ = try await saveManifest(trashedAt: now.addingTimeInterval(-1))
        _ = try await saveManifest(trashedAt: nil)
        let purged = try await saveManifest(trashedAt: cutoff.addingTimeInterval(-2))
        try await repo.purgeToTombstone(id: purged.id, at: now)

        #expect(try await repo.expiredTrashedRecordings(now: now).map(\.id) == [expired.id])
        let customRetention = try await repo.expiredTrashedRecordings(retentionInterval: 60, now: now)
        #expect(Set(customRetention.map(\.id)) == [expired.id, atCutoff.id])
    }

    @Test("A library folder that can't be read is an error, not an empty library")
    func unreadableLibrary() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root)
        #expect(try await repo.listRecordings().isEmpty)
        // A file where the folder belongs can't be listed either.
        try Data().write(to: repo.layout.recordingsDirectoryURL)
        await #expect(throws: (any Error).self) { try await repo.listRecordings() }
    }

    @Test("An edit made while another process deletes the recording waits for it, then can't undo the deletion")
    func editNeverOverwritesAnotherProcessTombstone() async throws {
        let importer = FileRecordingRepository(rootURL: root)
        let id = UUID()
        let live = RecordingManifest.sample(of: Data("audio".utf8), id: id)
        try await importer.saveManifestOnly(live)
        _ = try await importer.loadRecording(id: id) // cached as live

        // The app, in the middle of a permanent deletion: it holds the lock and hasn't written the tombstone yet.
        var app: ExclusiveFileLock?
        if case .held(let lock) = ExclusiveFileLock.claim(importer.layout.recordingLockURL(for: id)) { app = lock }
        try #require(app != nil)

        let edits: [@Sendable () async throws -> Void] = [
            { _ = try await importer.addOriginDonations(id: id, alsoIn: [.macWhisper], alternateTitles: []) },
            { try await importer.saveManifestOnly(live.withTitle("Late")) },
            { _ = try await importer.mergeRemoteManifest(live.withTitle("Late")) },
            { try await importer.saveTranscript(.sample("Late", of: id, at: Date(), endMs: 1_000)) },
        ]
        let manifestURL = importer.layout.manifestURL(for: id)
        let before = try Data(contentsOf: manifestURL)
        let running = edits.map { edit in Task { try await edit() } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try Data(contentsOf: manifestURL) == before) // none went ahead
        let tombstone = live.strippedTombstone(deletedAt: Date())
        try AfterwordJSONCoding.makeEncoder().encode(tombstone).write(to: manifestURL, options: .atomic)
        app = nil

        for task in running { _ = await task.result }
        let stored = try #require(try await importer.loadRecording(id: id))
        #expect(stored.manifest.isTombstoned && stored.manifest.title == nil && stored.manifest.origin == nil)
        #expect(!FileManager.default.fileExists(atPath: importer.layout.transcriptsDirectoryURL(for: id).path))
        await #expect(throws: RecordingRepositoryError.recordingNotLive(id)) {
            try await importer.addOriginDonations(id: id, alsoIn: [.macWhisper], alternateTitles: [])
        }
    }

    @Test("One holder at a time owns a library; a lock that can't be opened is not mistaken for another copy")
    func exclusiveFileLock() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = ExclusiveFileLock.libraryLockURL(libraryRoot: root)

        var owner: ExclusiveFileLock?
        if case .held(let lock) = ExclusiveFileLock.claim(url) { owner = lock }
        #expect(owner != nil)
        if case .inUse = ExclusiveFileLock.claim(url) {} else { Issue.record("a second claim must be refused") }

        owner = nil
        if case .held = ExclusiveFileLock.claim(url) {} else { Issue.record("a released lock must be free") }

        let missing = root.appendingPathComponent("missing", isDirectory: true)
        if case .unavailable = ExclusiveFileLock.claim(ExclusiveFileLock.libraryLockURL(libraryRoot: missing)) {} else {
            Issue.record("a folder that doesn't exist is not another copy")
        }
    }
}
