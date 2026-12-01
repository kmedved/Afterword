import Foundation
import Testing
@testable import AfterwordCore

/// Regression tests for bugs found in the December 2026 top-to-bottom audit.
@Suite("Audit Regressions: Dates, Merges, Watch Intake, Queue, and Exports")
struct RegressionAuditTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AfterwordAuditTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private struct DateBox: Codable, Equatable {
        let date: Date
    }

    private func roundTrip(_ date: Date) throws -> Date {
        let data = try AfterwordJSONCoding.makeEncoder().encode(DateBox(date: date))
        return try AfterwordJSONCoding.makeDecoder().decode(DateBox.self, from: data).date
    }

    private func encodedString(_ date: Date) throws -> String {
        let data = try AfterwordJSONCoding.makeEncoder().encode(DateBox(date: date))
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Dates

    @Test("Dates round to the nearest millisecond and survive repeated save/load cycles unchanged")
    func millisecondRoundTripIsStable() throws {
        let rounded = try encodedString(Date(timeIntervalSince1970: 1_796_060_000.3337))
        #expect(rounded.contains(".334Z"))

        // Deterministic inputs around the half-millisecond rounding boundary and across eras.
        let fractions: [Double] = [0, 0.0001, 0.0004, 0.00049, 0.00051, 0.0006, 0.0009, 0.3337, 0.9995, 0.99951]
        let bases: [Double] = [0, 1_000_000_000, 1_700_000_000, 1_796_060_000, 2_000_000_000]
        for base in bases {
            for fraction in fractions {
                let raw = base + fraction
                let first = try roundTrip(Date(timeIntervalSince1970: raw))
                let second = try roundTrip(first)
                let third = try roundTrip(second)
                #expect(try encodedString(first) == encodedString(second))
                #expect(try encodedString(second) == encodedString(third))
                // Within half a millisecond of the input, allowing for the input's own floating-point spacing.
                #expect(abs(first.timeIntervalSince1970 - raw) <= 0.0005 + raw.ulp * 4)
            }
        }
    }

    @Test("A same-millisecond speaker rename keeps its +1 ms bump after a save/load cycle")
    func renameBumpSurvivesPersistence() throws {
        for offset in 0..<500 {
            let completed = Date(timeIntervalSince1970: 1_796_060_000 + Double(offset) * 0.001 + 0.0004)
            let transcript = Transcript(
                recordingId: UUID(), engine: "parakeet", localeIdentifier: "en_US", completedAt: completed,
                segments: [TranscriptSegment(startMs: 0, endMs: 1_000, text: "Hi", speaker: "Speaker 1")]
            )
            let stored = try AfterwordJSONCoding.makeDecoder().decode(
                Transcript.self, from: AfterwordJSONCoding.makeEncoder().encode(transcript)
            )
            let renamed = stored.renamingSpeaker("Speaker 1", to: "Alex", updatedAt: stored.completedAt)
            let reloaded = try AfterwordJSONCoding.makeDecoder().decode(
                Transcript.self, from: AfterwordJSONCoding.makeEncoder().encode(renamed)
            )
            #expect(reloaded.completedAt > stored.completedAt)
        }
    }

    // MARK: - Manifest merge

    private func manifest(
        id: UUID = UUID(),
        title: String? = nil,
        titleModifiedAt: Date? = nil,
        trashedAt: Date? = nil,
        trashedModifiedAt: Date? = nil
    ) -> RecordingManifest {
        RecordingManifest(
            id: id, createdAt: Date(timeIntervalSince1970: 1_796_060_000), sourceDevice: .iPhone,
            audioFilename: "audio.aac", durationMs: 1_000, audioByteCount: 3,
            audioSHA256: AudioDigest.sha256Hex(data: Data([1, 2, 3])),
            title: title, titleModifiedAt: titleModifiedAt, trashedAt: trashedAt, trashedModifiedAt: trashedModifiedAt
        )
    }

    @Test("Equal timestamps merge to the same title and trash state on both devices")
    func mergeTiesAreSymmetric() {
        let id = UUID()
        let stamp = Date(timeIntervalSince1970: 1_796_060_100)
        let phone = manifest(id: id, title: "Standup", titleModifiedAt: stamp)
        let mac = manifest(id: id, title: "Planning", titleModifiedAt: stamp)
        let onPhone = RecordingManifest.merge(local: phone, server: mac)
        let onMac = RecordingManifest.merge(local: mac, server: phone)
        #expect(onPhone.title == onMac.title)

        let trashed = manifest(id: id, trashedAt: stamp, trashedModifiedAt: stamp)
        let restored = manifest(id: id, trashedAt: nil, trashedModifiedAt: stamp)
        #expect(RecordingManifest.merge(local: trashed, server: restored).trashedAt
            == RecordingManifest.merge(local: restored, server: trashed).trashedAt)
    }

    @Test("Title and trash edits always advance their modification time")
    func editsAreMonotonic() {
        let later = Date(timeIntervalSince1970: 1_796_060_500)
        let earlier = Date(timeIntervalSince1970: 1_796_060_000)
        let renamed = manifest(title: "A", titleModifiedAt: later).withTitle("B", modifiedAt: earlier)
        #expect((renamed.titleModifiedAt ?? .distantPast) > later)

        let trashed = manifest(trashedAt: later, trashedModifiedAt: later).withTrashedAt(nil, modifiedAt: earlier)
        #expect((trashed.trashedModifiedAt ?? .distantPast) > later)
        // The restore must beat the trash it follows when merged.
        let merged = RecordingManifest.merge(
            local: trashed,
            server: manifest(id: trashed.id, trashedAt: later, trashedModifiedAt: later)
        )
        #expect(merged.trashedAt == nil)
    }

    // MARK: - Repository atomic helpers

    @Test("mergeRemoteManifest keeps a newer local rename and reports a live recording leaving the library")
    func mergeRemoteManifestIsAtomic() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root)
        let id = UUID()
        let base = manifest(id: id)
        try await repo.saveManifestOnly(base.withTitle("Local", modifiedAt: Date(timeIntervalSince1970: 1_796_060_900)))

        let server = base
            .withTitle("Server", modifiedAt: Date(timeIntervalSince1970: 1_796_060_100))
            .withTrashedAt(Date(timeIntervalSince1970: 1_796_060_200), modifiedAt: Date(timeIntervalSince1970: 1_796_060_200))
        let result = try await repo.mergeRemoteManifest(server)
        #expect(result.merged.title == "Local")
        #expect(result.merged.isTrashed)
        #expect(result.becameRemoved)
        #expect(try await repo.loadRecording(id: id)?.manifest == result.merged)
    }

    // MARK: - Watch intake

    private func makeWatchFixture(root: URL) throws -> (RecordingManifest, URL) {
        let bytes = Data("watch-audio".utf8)
        let source = root.appendingPathComponent("incoming.aac")
        try bytes.write(to: source)
        let manifest = RecordingManifest(
            id: UUID(), createdAt: Date(timeIntervalSince1970: 1_796_060_000), sourceDevice: .appleWatch,
            audioFilename: "audio.aac", durationMs: 1_000, audioByteCount: Int64(bytes.count),
            audioSHA256: AudioDigest.sha256Hex(data: bytes)
        )
        return (manifest, source)
    }

    @Test("Watch audio for a recording already in Trash is stored (still trashed), not acknowledged and dropped")
    func watchAudioForTrashedRecordingIsKept() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root.appendingPathComponent("Store"))
        let inbox = try WatchInboxHandler(repository: repo, ledgerFileURL: root.appendingPathComponent("ledger.json"))
        let (manifest, source) = try makeWatchFixture(root: root)

        let trashedAt = Date(timeIntervalSince1970: 1_796_060_500)
        try await repo.saveManifestOnly(manifest.withTrashedAt(trashedAt, modifiedAt: trashedAt))

        let outcome = try await inbox.commitTakenFile(durableFileURL: source, metadata: WatchTransferMetadata(manifest: manifest))
        #expect(outcome.disposition == .attachedToExistingRecording)
        let stored = try await repo.loadRecording(id: manifest.id)
        #expect(stored?.hasLocalAudio == true)
        #expect(stored?.manifest.isTrashed == true)
        #expect(await inbox.ledgerEntry(for: manifest.id) != nil)

        // Restoring from Trash brings back a playable recording.
        try await repo.restoreRecording(id: manifest.id)
        #expect(try await repo.loadRecording(id: manifest.id)?.hasLocalAudio == true)
    }

    @Test("Watch audio for a permanently deleted recording is acknowledged without being stored")
    func watchAudioForTombstoneIsAcknowledgedOnly() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root.appendingPathComponent("Store"))
        let inbox = try WatchInboxHandler(repository: repo, ledgerFileURL: root.appendingPathComponent("ledger.json"))
        let (manifest, source) = try makeWatchFixture(root: root)

        try await repo.saveManifestOnly(manifest.strippedTombstone(deletedAt: Date(timeIntervalSince1970: 1_796_060_500)))

        let outcome = try await inbox.commitTakenFile(durableFileURL: source, metadata: WatchTransferMetadata(manifest: manifest))
        #expect(outcome.disposition == .acknowledgedAlreadyDeleted)
        let stored = try await repo.loadRecording(id: manifest.id)
        #expect(stored?.manifest.isTombstoned == true)
        #expect(stored?.hasLocalAudio == false)
    }

    @Test("A corrupt Watch ingest ledger or outbox index is backed up instead of failing initialization")
    func corruptWatchStateIsBackedUp() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = root.appendingPathComponent("ledger.json")
        try Data("{not json".utf8).write(to: ledger)
        let inbox = try WatchInboxHandler(repository: FileRecordingRepository(rootURL: root), ledgerFileURL: ledger)
        #expect(await inbox.ledgerEntry(for: UUID()) == nil)

        let outboxDir = root.appendingPathComponent("Outbox", isDirectory: true)
        try FileManager.default.createDirectory(at: outboxDir, withIntermediateDirectories: true)
        try Data("[{".utf8).write(to: outboxDir.appendingPathComponent("outbox.json"))
        let outbox = try WatchOutbox(directoryURL: outboxDir)
        #expect(await outbox.allItems().isEmpty)

        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
            + FileManager.default.contentsOfDirectory(atPath: outboxDir.path)
        #expect(files.filter { $0.contains(".corrupt-") }.count == 2)
    }

    // MARK: - Transcription queue

    private func recording(id: UUID = UUID(), offset: TimeInterval, transcripts: [Transcript] = []) -> StoredRecording {
        StoredRecording(
            manifest: RecordingManifest(
                id: id, createdAt: Date(timeIntervalSince1970: 1_796_060_000 + offset), sourceDevice: .iPhone,
                audioFilename: "audio.aac", durationMs: 1_000, audioByteCount: 3,
                audioSHA256: AudioDigest.sha256Hex(data: Data([1, 2, 3])), localeIdentifier: "de_DE"
            ),
            audioURL: URL(fileURLWithPath: "/tmp/\(id.uuidString)/audio.aac"),
            transcriptsByEngine: Dictionary(uniqueKeysWithValues: transcripts.map { ($0.engine, $0) })
        )
    }

    @Test("A failed queue write leaves no phantom in-flight attempt and keeps the manual retry queued")
    func failedWriteRollsBack() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("Queue", isDirectory: true)
        let stateURL = stateDir.appendingPathComponent("queue.json")
        let planner = try TranscriptionQueuePlanner(stateFileURL: stateURL)
        let rec = recording(offset: 0)
        try await planner.requestRetry(recordingId: rec.id, engineId: "parakeet")

        // Make the next write fail: replace the state directory with a plain file.
        try FileManager.default.removeItem(at: stateDir)
        try Data().write(to: stateDir)
        await #expect(throws: (any Error).self) {
            _ = try await planner.nextAttempt(from: [rec], defaultEngineID: "parakeet", includeAutomatic: false)
        }
        #expect(await planner.activeAttempt() == nil)
        #expect(await planner.pendingManualRetries().count == 1)

        // Once the disk recovers, the same retry runs.
        try FileManager.default.removeItem(at: stateDir)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let attempt = try await planner.nextAttempt(from: [rec], defaultEngineID: "parakeet", includeAutomatic: false)
        #expect(attempt?.key.recordingId == rec.id)
    }

    @Test("A corrupt queue file is backed up and the planner starts empty")
    func corruptQueueFileRecovers() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("queue.json")
        try Data("garbage".utf8).write(to: stateURL)
        let planner = try TranscriptionQueuePlanner(stateFileURL: stateURL)
        #expect(await planner.activeAttempt() == nil)
        #expect(await planner.pendingManualRetries().isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(names.contains { $0.hasPrefix("queue.corrupt-") })
    }

    @Test("Completing an attempt keeps a manual retry requested after it started")
    func markCompletedKeepsNewerRetry() async throws {
        let planner = try TranscriptionQueuePlanner()
        let rec = recording(offset: 0)
        let t0 = Date(timeIntervalSince1970: 1_796_070_000)
        try await planner.requestRetry(recordingId: rec.id, engineId: "whisperkit", now: t0)
        let attempt = try #require(
            try await planner.nextAttempt(
                from: [rec], defaultEngineID: "whisperkit", includeAutomatic: false, now: t0.addingTimeInterval(1)
            )
        )
        try await planner.requestRetry(
            recordingId: rec.id, engineId: "whisperkit", localeIdentifier: "it_IT", now: t0.addingTimeInterval(5)
        )
        #expect(try await planner.markCompleted(attemptId: attempt.attemptId))
        let pending = await planner.pendingManualRetries()
        #expect(pending.count == 1)
        #expect(pending.first?.localeIdentifier == "it_IT")
    }

    @Test("Removed recordings are pruned from retries, failures, and crash counts")
    func reconcileRemovedRecordingsPrunes() async throws {
        let planner = try TranscriptionQueuePlanner()
        let kept = recording(offset: 0)
        let removed = recording(offset: 1)
        try await planner.requestRetry(recordingId: removed.id, engineId: "parakeet")
        let attempt = try #require(
            try await planner.nextAttempt(from: [removed], defaultEngineID: "parakeet", includeAutomatic: false)
        )
        #expect(try await planner.markFailed(attemptId: attempt.attemptId, kind: .failed, message: "boom"))
        try await planner.requestRetry(recordingId: kept.id, engineId: "parakeet")

        try await planner.reconcileRemovedRecordings(liveIDs: [kept.id])
        #expect(await planner.allFailures().isEmpty)
        #expect(await planner.pendingManualRetries().map(\.key.recordingId) == [kept.id])
    }

    @Test("Automatic attempts carry no locale, and a hub upgrades a lower-quality transcript")
    func automaticAttemptsUseNoLocaleAndUpgrade() async throws {
        let planner = try TranscriptionQueuePlanner()
        let compact = Transcript(
            recordingId: UUID(), engine: "whisperkit", model: "large-v3-v20240930_turbo_632MB",
            localeIdentifier: "en_US", completedAt: Date(), segments: []
        )
        let id = UUID()
        let rec = recording(
            id: id,
            offset: 0,
            transcripts: [Transcript(
                recordingId: id, engine: compact.engine, model: compact.model,
                localeIdentifier: "en_US", completedAt: Date(), segments: []
            )]
        )
        #expect(try await planner.nextAttempt(from: [rec], defaultEngineID: "whisperkit") == nil)
        let upgrade = try await planner.nextAttempt(
            from: [rec], defaultEngineID: "whisperkit", preferredModel: "large-v3-v20240930_turbo"
        )
        #expect(upgrade?.key.recordingId == id)
        #expect(upgrade?.localeIdentifier == nil)
    }

    // MARK: - Exports and parsing

    @Test("WebVTT escapes markup characters and round-trips through the parser")
    func webVTTEscapingRoundTrips() throws {
        let transcript = Transcript(
            recordingId: UUID(), engine: "parakeet", localeIdentifier: "en_US", completedAt: Date(),
            segments: [TranscriptSegment(startMs: 0, endMs: 1_500, text: "I <3 R&D --> next", speaker: "Speaker 1")],
            speakerNames: ["Speaker 1": "Ann <PM>"]
        )
        let vtt = transcript.vttText
        #expect(!vtt.contains("<3"))
        #expect(vtt.contains("I &lt;3 R&amp;D --&gt; next"))
        let parsed = try SubtitleTranscriptParser.parseVTT(vtt)
        #expect(parsed.count == 1)
        #expect(parsed.first?.text == "I <3 R&D --> next")
        #expect(parsed.first?.speaker == "Ann <PM>")
    }

    @Test("SRT numbers cues sequentially, ends with a newline, and keeps blank lines out of cues")
    func srtNumberingAndBlankLines() throws {
        let transcript = Transcript(
            recordingId: UUID(), engine: "parakeet", localeIdentifier: "en_US", completedAt: Date(),
            segments: [
                TranscriptSegment(startMs: 0, endMs: 1_000, text: "First"),
                TranscriptSegment(startMs: 1_000, endMs: 2_000, text: "   "),
                TranscriptSegment(startMs: 2_000, endMs: 3_000, text: "Second\n\nline")
            ]
        )
        let srt = transcript.srtText
        #expect(srt.hasPrefix("1\n"))
        #expect(srt.contains("\n\n2\n"))
        #expect(!srt.contains("\n\n3\n"))
        #expect(srt.hasSuffix("\n"))
        let parsed = try SubtitleTranscriptParser.parseSRT(srt)
        #expect(parsed.map(\.text) == ["First", "Second line"])
    }

    @Test("WebVTT parser treats NOTE only as a whole word and accepts tab-separated cue settings")
    func webVTTParserKeywordsAndTabs() throws {
        let vtt = "WEBVTT\n\nNOTEBOOK-1\n00:00:01.000 --> 00:00:02.000\talign:start\nHello\n\nNOTE a comment\n\n00:00:03.000 --> 00:00:04.000\n<i>World</i>\n"
        let parsed = try SubtitleTranscriptParser.parseVTT(vtt)
        #expect(parsed.map(\.text) == ["Hello", "World"])
        #expect(parsed.first?.endMs == 2_000)
    }

    @Test("Fresh re-diarization drops stale labels and breaks ties by speaker number, not text")
    func speakerAlignmentFreshAndNumericTies() {
        let stale = [
            TranscriptSegment(startMs: 0, endMs: 1_000, text: "Matched", speaker: "Speaker 3"),
            TranscriptSegment(startMs: 60_000, endMs: 61_000, text: "Far away", speaker: "Speaker 3")
        ]
        let aligned = SpeakerAlignment.assignSpeakers(
            to: stale, turns: [DiarizedTurn(speakerId: "A", startMs: 0, endMs: 1_000)]
        )
        #expect(aligned[0].speaker == "Speaker 1")
        #expect(aligned[1].speaker == nil)

        // Ten speakers appear in order; a later segment overlaps "Speaker 2" and "Speaker 10" equally.
        var turns = (0..<10).map { DiarizedTurn(speakerId: "raw\($0)", startMs: $0 * 100, endMs: $0 * 100 + 100) }
        turns.append(DiarizedTurn(speakerId: "raw1", startMs: 5_000, endMs: 5_100))
        turns.append(DiarizedTurn(speakerId: "raw9", startMs: 5_100, endMs: 5_200))
        let tie = SpeakerAlignment.assignSpeakers(
            to: [TranscriptSegment(startMs: 5_050, endMs: 5_150, text: "Tie")], turns: turns
        )
        #expect(tie[0].speaker == "Speaker 2")
    }

    // MARK: - Batch 3 release-gate regressions

    @Test("Capture health: a stopped backend that already captured audio is finalized, never failed over")
    func captureHealthPreservesPrefix() {
        let baseline = CaptureHealthPolicy.Sample(writtenFrames: 0, fileBytes: 0)
        let stoppedWithAudio = CaptureHealthPolicy.Sample(writtenFrames: 36_000, fileBytes: 3_284)
        #expect(CaptureHealthPolicy.decide(
            previous: stoppedWithAudio, current: stoppedWithAudio, baseline: baseline,
            alive: false, isAppInForeground: true, consecutiveDropWindows: 0
        ) == .finalizePrefix)

        let cafBaseline = CaptureHealthPolicy.Sample(fileBytes: 4_096)
        let headerOnly = CaptureHealthPolicy.Sample(fileBytes: 4_096)
        #expect(CaptureHealthPolicy.decide(
            previous: cafBaseline, current: headerOnly, baseline: cafBaseline,
            alive: true, isAppInForeground: true, consecutiveDropWindows: 0
        ) == .failOver)
        #expect(CaptureHealthPolicy.decide(
            previous: cafBaseline, current: headerOnly, baseline: cafBaseline,
            alive: true, isAppInForeground: false, consecutiveDropWindows: 0
        ) == .finalizePrefix)

        let growing = CaptureHealthPolicy.Sample(writtenFrames: 48_000, fileBytes: 6_000)
        #expect(CaptureHealthPolicy.decide(
            previous: stoppedWithAudio, current: growing, baseline: baseline,
            alive: true, isAppInForeground: true, consecutiveDropWindows: 0
        ) == .keepRecording)
        #expect(CaptureHealthPolicy.decide(
            previous: stoppedWithAudio, current: growing, baseline: baseline,
            alive: true, isAppInForeground: true, consecutiveDropWindows: 2
        ) == .finalizePrefix)
    }

    @Test("Only the empty ADTS priming flush is discarded; short real or recovered drafts are kept")
    func emptyDraftDetection() {
        #expect(CaptureHealthPolicy.isEmptyDraft(isADTS: true, byteCount: 33, knownWrittenFrames: nil))
        #expect(!CaptureHealthPolicy.isEmptyDraft(isADTS: true, byteCount: 60, knownWrittenFrames: nil))
        #expect(CaptureHealthPolicy.isEmptyDraft(isADTS: true, byteCount: 60, knownWrittenFrames: 0))
        #expect(!CaptureHealthPolicy.isEmptyDraft(isADTS: true, byteCount: 60, knownWrittenFrames: 256))
        #expect(!CaptureHealthPolicy.isEmptyDraft(isADTS: false, byteCount: 4_200, knownWrittenFrames: nil))
        #expect(CaptureHealthPolicy.isEmptyDraft(isADTS: false, byteCount: 0, knownWrittenFrames: nil))
    }

    @Test("A corrupt same-size copy on the iPhone is repaired from the Watch delivery before any receipt")
    func watchIntakeRepairsCorruptDestination() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root.appendingPathComponent("Store"))
        let inbox = try WatchInboxHandler(repository: repo, ledgerFileURL: root.appendingPathComponent("ledger.json"))
        let (manifest, source) = try makeWatchFixture(root: root)
        let good = try Data(contentsOf: source)

        // First delivery stores the audio and records the ledger.
        let firstCopy = root.appendingPathComponent("first.aac")
        try FileManager.default.copyItem(at: source, to: firstCopy)
        _ = try await inbox.commitTakenFile(durableFileURL: firstCopy, metadata: WatchTransferMetadata(manifest: manifest))

        // The stored copy gets corrupted (same length, different bytes).
        let storedURL = repo.layout.audioURL(for: manifest.id, filename: manifest.audioFilename)
        try Data(repeating: 0x41, count: good.count).write(to: storedURL)

        // A redelivery (ledger hit) must repair it rather than acknowledge the corrupt copy.
        let outcome = try await inbox.commitTakenFile(durableFileURL: source, metadata: WatchTransferMetadata(manifest: manifest))
        #expect(outcome.disposition == .attachedToExistingRecording)
        #expect(try AudioDigest.sha256Hex(fileURL: storedURL) == manifest.audioSHA256)

        // A healthy copy is simply deduplicated.
        let again = root.appendingPathComponent("again.aac")
        try good.write(to: again)
        let dedup = try await inbox.commitTakenFile(durableFileURL: again, metadata: WatchTransferMetadata(manifest: manifest))
        #expect(dedup.disposition == .deduplicatedMatchingDigest)
    }

    @Test("Manifest merge gives the same result in either order")
    func mergeIsCommutative() {
        let id = UUID()
        let t1 = Date(timeIntervalSince1970: 1_796_060_100)
        let t2 = Date(timeIntervalSince1970: 1_796_060_200)
        let pairs: [(RecordingManifest, RecordingManifest)] = [
            (manifest(id: id, title: "Alpha"), manifest(id: id, title: "Beta")),
            (manifest(id: id, title: "Alpha"), manifest(id: id, title: nil)),
            (manifest(id: id, title: "Alpha", titleModifiedAt: t1), manifest(id: id, title: "Beta", titleModifiedAt: t1)),
            (manifest(id: id, title: "Alpha", titleModifiedAt: t1), manifest(id: id, title: "Beta", titleModifiedAt: t2)),
            (manifest(id: id, trashedAt: t1, trashedModifiedAt: t2), manifest(id: id, trashedAt: t2, trashedModifiedAt: t2)),
            (manifest(id: id, trashedAt: t1, trashedModifiedAt: t2), manifest(id: id, trashedAt: nil, trashedModifiedAt: t2)),
            (manifest(id: id, trashedAt: t1), manifest(id: id))
        ]
        for (a, b) in pairs {
            #expect(RecordingManifest.merge(local: a, server: b) == RecordingManifest.merge(local: b, server: a))
        }
    }

    @Test("Releasing or recovering an attempt never replaces a newer retry of the same job")
    func cancellationKeepsNewerRetry() async throws {
        let planner = try TranscriptionQueuePlanner()
        let rec = recording(offset: 0)
        let t0 = Date(timeIntervalSince1970: 1_796_080_000)
        try await planner.requestRetry(recordingId: rec.id, engineId: "whisperkit", localeIdentifier: "de_DE", now: t0)
        let attempt = try #require(
            try await planner.nextAttempt(from: [rec], defaultEngineID: "whisperkit", includeAutomatic: false, now: t0.addingTimeInterval(1))
        )
        try await planner.requestRetry(
            recordingId: rec.id, engineId: "whisperkit", localeIdentifier: "it_IT", now: t0.addingTimeInterval(5)
        )
        #expect(try await planner.releaseActiveAttempt(attemptId: attempt.attemptId, preserveManualRetry: true))
        let pending = await planner.pendingManualRetries()
        #expect(pending.map(\.localeIdentifier) == ["it_IT"])
    }

    @Test("A failed queue write leaves the in-memory queue exactly as persisted")
    func queueMutationsRollBack() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appendingPathComponent("Queue", isDirectory: true)
        let planner = try TranscriptionQueuePlanner(stateFileURL: stateDir.appendingPathComponent("queue.json"))
        let rec = recording(offset: 0)
        try await planner.requestRetry(recordingId: rec.id, engineId: "parakeet")
        let attempt = try #require(
            try await planner.nextAttempt(from: [rec], defaultEngineID: "parakeet", includeAutomatic: false)
        )

        try FileManager.default.removeItem(at: stateDir)
        try Data().write(to: stateDir)
        await #expect(throws: (any Error).self) {
            try await planner.requestRetry(recordingId: UUID(), engineId: "parakeet")
        }
        #expect(await planner.pendingManualRetries().isEmpty)
        await #expect(throws: (any Error).self) {
            _ = try await planner.markCompleted(attemptId: attempt.attemptId)
        }
        #expect(await planner.activeAttempt()?.attemptId == attempt.attemptId)

        try FileManager.default.removeItem(at: stateDir)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        #expect(try await planner.markCompleted(attemptId: attempt.attemptId))
        #expect(await planner.activeAttempt() == nil)
    }

    @Test("Resetting a speaker name isn't undone by merging with an older copy that still has the name")
    func speakerNameResetSurvivesMerge() {
        let base = Transcript(
            recordingId: UUID(), engine: "parakeet", localeIdentifier: "en_US",
            completedAt: Date(timeIntervalSince1970: 1_796_060_000),
            segments: [TranscriptSegment(startMs: 0, endMs: 1_000, text: "Hi", speaker: "Speaker 1")]
        )
        let named = base.renamingSpeaker("Speaker 1", to: "Alex", updatedAt: Date(timeIntervalSince1970: 1_796_060_100))
        let reset = named.renamingSpeaker("Speaker 1", to: nil, updatedAt: Date(timeIntervalSince1970: 1_796_060_200))
        #expect(reset.speakerNames == nil)
        #expect(reset.mergingSpeakerNames(from: named).speakerNames == nil)
        #expect(named.mergingSpeakerNames(from: reset).speakerNames == nil)

        // A name set on the other device for a different speaker still merges in.
        let twoSpeakers = Transcript(
            recordingId: base.recordingId, engine: "parakeet", localeIdentifier: "en_US",
            completedAt: base.completedAt,
            segments: [
                TranscriptSegment(startMs: 0, endMs: 1_000, text: "Hi", speaker: "Speaker 1"),
                TranscriptSegment(startMs: 1_000, endMs: 2_000, text: "Hey", speaker: "Speaker 2")
            ]
        )
        let phone = twoSpeakers.renamingSpeaker("Speaker 1", to: "Alex", updatedAt: Date(timeIntervalSince1970: 1_796_060_300))
        let mac = twoSpeakers.renamingSpeaker("Speaker 2", to: "Bea", updatedAt: Date(timeIntervalSince1970: 1_796_060_400))
        let merged = mac.mergingSpeakerNames(from: phone)
        #expect(merged.speakerNames == ["Speaker 1": "Alex", "Speaker 2": "Bea"])
    }

    @Test("A recording in Trash that is permanently deleted remotely counts as removed")
    func trashedToTombstoneIsRemoval() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root)
        let stamp = Date(timeIntervalSince1970: 1_796_060_500)
        let trashed = manifest().withTrashedAt(stamp, modifiedAt: stamp)
        try await repo.saveManifestOnly(trashed)
        let result = try await repo.mergeRemoteManifest(trashed.strippedTombstone(deletedAt: stamp.addingTimeInterval(60)))
        #expect(result.becameRemoved)
        #expect(result.merged.isTombstoned)
    }

    // MARK: - Final release-gate regressions

    @Test("A ledger entry without any library recording re-commits the delivery instead of acknowledging a deletion")
    func ledgerWithoutRecordingRecommits() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let (manifest, source) = try makeWatchFixture(root: root)

        // First library ingests and records the ledger…
        let firstRepo = FileRecordingRepository(rootURL: root.appendingPathComponent("StoreA"))
        let firstInbox = try WatchInboxHandler(repository: firstRepo, ledgerFileURL: ledgerURL)
        let firstCopy = root.appendingPathComponent("first.aac")
        try FileManager.default.copyItem(at: source, to: firstCopy)
        _ = try await firstInbox.commitTakenFile(durableFileURL: firstCopy, metadata: WatchTransferMetadata(manifest: manifest))

        // …then the library is lost but the ledger survives.
        let freshRepo = FileRecordingRepository(rootURL: root.appendingPathComponent("StoreB"))
        let inbox = try WatchInboxHandler(repository: freshRepo, ledgerFileURL: ledgerURL)
        let outcome = try await inbox.commitTakenFile(durableFileURL: source, metadata: WatchTransferMetadata(manifest: manifest))
        #expect(outcome.disposition == .committedNew)
        #expect(try await freshRepo.loadRecording(id: manifest.id)?.hasLocalAudio == true)
    }

    @Test("A missing outbox index is rebuilt from item manifests, and legacy items get one backfilled")
    func outboxRebuildsMissingIndexAndBackfills() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let outboxDir = root.appendingPathComponent("Outbox", isDirectory: true)
        let (manifest, source) = try makeWatchFixture(root: root)
        do {
            let outbox = try WatchOutbox(directoryURL: outboxDir)
            _ = try await outbox.enqueue(manifest: manifest, stagedAudioURL: source, removeStagedSource: false)
        }
        let itemManifest = outboxDir.appendingPathComponent(manifest.id.uuidString)
            .appendingPathComponent(WatchOutbox.itemManifestFilename)

        // Legacy layout: valid index, no per-item manifest -> backfilled on load.
        try FileManager.default.removeItem(at: itemManifest)
        _ = try WatchOutbox(directoryURL: outboxDir)
        #expect(FileManager.default.fileExists(atPath: itemManifest.path))

        // Index deleted entirely -> rebuilt from the item manifest, still waiting to send.
        try FileManager.default.removeItem(at: outboxDir.appendingPathComponent("outbox.json"))
        let rebuilt = try WatchOutbox(directoryURL: outboxDir)
        let items = await rebuilt.allItems()
        #expect(items.map(\.id) == [manifest.id])
        #expect(items.first?.deliveryState == .savedOnWatch)
    }

    @Test("A queued retry for the same job survives release even with an identical timestamp")
    func queuedRetryWinsTimestampTie() async throws {
        let planner = try TranscriptionQueuePlanner()
        let rec = recording(offset: 0)
        let t0 = Date(timeIntervalSince1970: 1_796_090_000)
        try await planner.requestRetry(recordingId: rec.id, engineId: "parakeet", localeIdentifier: "de_DE", now: t0)
        let attempt = try #require(
            try await planner.nextAttempt(from: [rec], defaultEngineID: "parakeet", includeAutomatic: false, now: t0)
        )
        try await planner.requestRetry(recordingId: rec.id, engineId: "parakeet", localeIdentifier: "it_IT", now: t0)
        #expect(try await planner.releaseActiveAttempt(attemptId: attempt.attemptId))
        #expect(await planner.pendingManualRetries().map(\.localeIdentifier) == ["it_IT"])
    }

    @Test("Merging a fetched transcript keeps a stronger local model and a local speaker reset")
    func mergeRemoteTranscriptIsQualityAndResetAware() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = FileRecordingRepository(rootURL: root)
        let base = manifest()
        try await repo.saveManifestOnly(base)
        let segments = [TranscriptSegment(startMs: 0, endMs: 1_000, text: "Hi", speaker: "Speaker 1")]
        let flagship = Transcript(
            recordingId: base.id, engine: "whisperkit", model: "large-v3-v20240930_turbo",
            localeIdentifier: "en_US", completedAt: Date(timeIntervalSince1970: 1_796_060_000), segments: segments
        )
        try await repo.saveTranscript(flagship)

        let compact = Transcript(
            recordingId: base.id, engine: "whisperkit", model: "large-v3-v20240930_turbo_632MB",
            localeIdentifier: "en_US", completedAt: Date(timeIntervalSince1970: 1_796_070_000), segments: segments
        )
        let kept = try await repo.mergeRemoteTranscript(compact)
        #expect(kept.stored.model == flagship.model)
        #expect(kept.needsUpload)

        // A newer local reset beats an older remote copy of the same model that still has the name.
        let named = flagship.renamingSpeaker("Speaker 1", to: "Alex", updatedAt: Date(timeIntervalSince1970: 1_796_060_100))
        let reset = named.renamingSpeaker("Speaker 1", to: nil, updatedAt: Date(timeIntervalSince1970: 1_796_060_200))
        try await repo.saveTranscript(reset)
        let afterMerge = try await repo.mergeRemoteTranscript(named)
        #expect(afterMerge.stored.speakerNames == nil)
        #expect(try await repo.loadRecording(id: base.id)?.transcriptsByEngine["whisperkit"]?.speakerNames == nil)
    }
}
