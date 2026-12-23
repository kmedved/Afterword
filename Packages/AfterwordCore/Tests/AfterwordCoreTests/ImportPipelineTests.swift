#if os(macOS)
import AVFoundation
import Foundation
import Testing
@testable import AfterwordCore

/// End-to-end import scenario on synthetic sources, used by the three release gates:
/// 1. nothing lost, doubled, or resurrected across interrupted and repeated runs (including trash/purge replays);
/// 2. zero destructive false merges on re-wrapped files, trims, silence, and simultaneous captures;
/// 3. zero unapproved uploads, automatic transcription jobs, or iPhone audio downloads in a pilot.
///
/// The sources are written and encoded once; each scenario works on its own copy of them.
final class ImportScenario: Sendable {
    let root: URL
    let existingID: UUID

    var library: URL { root.appendingPathComponent("Library", isDirectory: true) }
    var staging: URL { root.appendingPathComponent("ImportStaging", isDirectory: true) }
    var jprDir: URL { root.appendingPathComponent("JPR", isDirectory: true) }
    var memosDir: URL { root.appendingPathComponent("VoiceMemosExport", isDirectory: true) }
    var snapshotDirectory: URL { root.appendingPathComponent("MacWhisperSnapshot", isDirectory: true) }

    /// The UTC start of a Just Press Record folder recorded on a device at UTC-5 (folder = local wall clock).
    static func jprStart(_ folder: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: -5 * 3_600)
        formatter.dateFormat = "yyyy-MM-dd/HH-mm-ss"
        return formatter.date(from: folder)!
    }

    static let t1 = jprStart("2025-03-03/09-40-12")

    private static let template: Result<ImportScenario, any Error> = Result {
        atexit { try? FileManager.default.removeItem(at: ImportScenario.template.get().root) }
        let scenario = ImportScenario(root: ImportFixtures.tempDirectory("ImportScenario"), existingID: UUID())
        try scenario.writeSources()
        return scenario
    }

    private init(root: URL, existingID: UUID) {
        self.root = root
        self.existingID = existingID
    }

    convenience init() throws {
        let template = try Self.template.get()
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("ImportScenario-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: template.root, to: copy)
        self.init(root: copy, existingID: template.existingID)
    }

    private func writeSources() throws {
        try FileManager.default.createDirectory(at: memosDir, withIntermediateDirectories: true)
        let snapshot = try ImportSourceFixtures.MacWhisperSnapshot(directory: snapshotDirectory)
        let scratch = root.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let hour: TimeInterval = 3_600
        let day: TimeInterval = 86_400

        // S1: Watch capture in JPR (with an Apple Speech transcript) + the same coded audio re-wrapped in MacWhisper.
        let s1 = ImportFixtures.speechLike(seconds: 60, seed: 1)
        let j1 = try ImportSourceFixtures.writeJPR(root: jprDir, relative: "2025-03-03/09-40-12", samples: s1, watch: true,
                                                   recordedAt: Self.t1, words: [(0.5, 0.4, "alpha"), (1.0, 0.3, "beta"), (4.0, 0.5, "gamma")])
        let m1File = scratch.appendingPathComponent("m1.m4a")
        try ImportFixtures.rewrap(j1, to: m1File, creationTime: Self.t1.addingTimeInterval(300))
        let alex = try snapshot.addSpeaker(name: "Alex", stub: false)
        let stub = try snapshot.addSpeaker(name: "Speaker 2", stub: true)
        try snapshot.addSession(audio: m1File, created: Self.t1.addingTimeInterval(30 * day), title: "Planning call",
                                lines: [(0, 1_000, "one", alex), (1_000, 2_000, "two", stub), (2_000, 3_000, "three", alex)])

        // S2: the same meeting captured simultaneously on iPhone and Watch (different microphones).
        let t2 = Self.jprStart("2025-03-05/14-00-00")
        let s2 = ImportFixtures.speechLike(seconds: 60, seed: 2)
        try ImportSourceFixtures.writeJPR(root: jprDir, relative: "2025-03-05/14-00-00", samples: s2, watch: false, recordedAt: t2)
        try ImportSourceFixtures.writeJPR(root: jprDir, relative: "2025-03-05/14-00-03", samples: ImportFixtures.otherMicrophone(s2, delaySamples: 3_200, seed: 9),
                                          watch: true, recordedAt: t2.addingTimeInterval(3))

        // S3: a Voice Memo, in MacWhisper (session + MacWhisper's second copy) and in a Voice Memos export.
        let t3 = Self.t1.addingTimeInterval(4 * day)
        let raw3 = try ImportFixtures.writeM4A(ImportFixtures.speechLike(seconds: 50, seed: 3), to: scratch.appendingPathComponent("raw3.m4a"))
        let memoFile = memosDir.appendingPathComponent("Memo.m4a")
        try ImportFixtures.rewrap(raw3, to: memoFile, creationTime: t3)
        let memoID = UUID()
        try snapshot.addVoiceMemo(id: memoID, audio: memoFile, created: t3.addingTimeInterval(5 * hour), title: "Memo")
        try snapshot.addSession(audio: memoFile, created: t3.addingTimeInterval(5 * hour), title: nil,
                                engine: "whisperKit", model: "openai_whisper-large-v3-v20240930", voiceMemoID: memoID,
                                lines: [(0, 2_000, "memo words", nil)])

        // S4: a JPR recording and a re-encoded copy in MacWhisper → possible duplicate (review only).
        let t4 = Self.jprStart("2025-03-09/08-00-00")
        let s4 = ImportFixtures.speechLike(seconds: 70, seed: 4)
        try ImportSourceFixtures.writeJPR(root: jprDir, relative: "2025-03-09/08-00-00", samples: s4, watch: true, recordedAt: t4)
        let m4raw = try ImportFixtures.writeM4A(s4, to: scratch.appendingPathComponent("m4raw.m4a"), bitRate: 24_000)
        let m4 = scratch.appendingPathComponent("m4.m4a")
        try ImportFixtures.rewrap(m4raw, to: m4, creationTime: t4.addingTimeInterval(2 * hour))
        try snapshot.addSession(audio: m4, created: t4.addingTimeInterval(20 * day), title: "Re-encoded")

        // S5: a JPR recording and a trimmed AIFF copy in MacWhisper → overlap (keep both).
        let t5 = Self.jprStart("2025-03-11/10-00-00")
        let s5 = ImportFixtures.speechLike(seconds: 90, seed: 5)
        try ImportSourceFixtures.writeJPR(root: jprDir, relative: "2025-03-11/10-00-00", samples: s5, watch: false, recordedAt: t5)
        let m5 = try ImportFixtures.writeAIFF(Array(s5[(16_000 * 30)...]), to: scratch.appendingPathComponent("m5.aiff"))
        try snapshot.addSession(audio: m5, created: t5.addingTimeInterval(hour), title: "Trimmed")

        // Two different silent captures of the same length → never merged.
        let t6 = Self.jprStart("2025-03-13/07-00-00")
        let silence = [Float](repeating: 0, count: 16_000 * 40)
        try ImportSourceFixtures.writeJPR(root: jprDir, relative: "2025-03-13/07-00-00", samples: silence, watch: true, recordedAt: t6)
        try ImportSourceFixtures.writeJPR(root: jprDir, relative: "2025-03-13/08-00-00", samples: silence, watch: true, recordedAt: t6.addingTimeInterval(hour))

        // A podcast episode and a deleted session in MacWhisper.
        try snapshot.addPodcastSession(created: Self.t1)
        try snapshot.addSession(audio: memoFile, created: Self.t1, title: "Deleted", deleted: true)

        // The library already holds an Afterword capture; MacWhisper holds a byte-identical copy.
        let eAudio = try ImportFixtures.writeM4A(ImportFixtures.speechLike(seconds: 45, seed: 7), to: scratch.appendingPathComponent("e.m4a"))
        let sha = try AudioDigest.sha256Hex(fileURL: eAudio)
        let manifest = RecordingManifest(
            id: existingID, createdAt: Self.t1.addingTimeInterval(12 * day), sourceDevice: .iPhone, audioFilename: "audio.m4a",
            durationMs: 45_000, audioByteCount: ImportSourceSupport.fileSize(eAudio), audioSHA256: sha, title: "Native"
        )
        let layout = RecordingStoreLayout(rootURL: library)
        try FileManager.default.createDirectory(at: layout.recordingDirectoryURL(for: existingID), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: eAudio, to: layout.audioURL(for: existingID, filename: "audio.m4a"))
        try AfterwordJSONCoding.makeEncoder().encode(manifest).write(to: layout.manifestURL(for: existingID))
        try snapshot.addSession(audio: eAudio, created: Self.t1.addingTimeInterval(13 * day), title: "Copy of native")
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func readers() -> [any ImportSourceReader] {
        let sources = staging.appendingPathComponent("sources")
        return [
            AfterwordLibrarySource(libraryRoot: library),
            JustPressRecordSource(path: jprDir, stagingDirectory: sources),
            MacWhisperSource(snapshotDirectory: snapshotDirectory),
            VoiceMemosSource(path: memosDir, stagingDirectory: sources)
        ]
    }

    var ledger: ImportLedger { ImportLedger(url: ImportLedger.defaultURL(libraryRoot: library)) }
    var repository: FileRecordingRepository { FileRecordingRepository(rootURL: library) }

    func plan(batch: String, extraReaders: [any ImportSourceReader] = []) throws -> ImportPlan {
        let layout = RecordingStoreLayout(rootURL: library)
        let planner = ImportPlanner(
            batchID: batch,
            readers: readers() + extraReaders,
            ledger: ImportLedgerIndex(entries: try ledger.entries()),
            libraryState: { id in
                guard let data = try? Data(contentsOf: layout.manifestURL(for: id)) else { return nil }
                return try? AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: data)
            },
            analysisCache: staging.appendingPathComponent("analysis-cache")
        )
        return planner.makePlan()
    }

    func committer(_ plan: ImportPlan, extraReaders: [any ImportSourceReader] = []) -> ImportCommitter {
        var committer = ImportCommitter(plan: plan, repository: repository, ledger: ledger, readers: readers() + extraReaders,
                                        stagingDirectory: staging.appendingPathComponent(plan.batchID))
        committer.pendingReviews = .keepBoth
        return committer
    }

    func allRecordings() async throws -> [StoredRecording] {
        try await repository.listRecordings(includeTrashed: true, includeTombstones: true)
    }
}

@Suite("Import pipeline: release gates", .serialized)
struct ImportPipelineTests {
    static func key(_ plan: ImportPlan, _ prefix: String) -> String {
        plan.candidates.first { $0.sourceKey.hasPrefix(prefix) }!.sourceKey
    }

    static func action(_ plan: ImportPlan, containing key: String) -> ImportAction? {
        plan.actions.first { $0.members.contains(key) }
    }

    @Test("Gate 2: dedupe merges only identical audio; trims, silence, re-encodes, and simultaneous captures stay separate")
    func gate2NoFalseMerges() throws {
        let scenario = try ImportScenario()
        let plan = try scenario.plan(batch: "batch-a")
        #expect(plan.sourceProblems.isEmpty)
        #expect(plan.candidates.count == 17)

        // Skips: podcast, deleted session, MacWhisper's second copy of the memo.
        let skips = plan.actions.filter { $0.kind == .skip }.compactMap(\.skipReason)
        #expect(skips.sorted { $0.rawValue < $1.rawValue } == [.deletedInSource, .podcastEpisode, .sourceDuplicateCopy])

        // Re-wrapped copy (same coded audio) merges into the JPR original, which wins.
        let j1 = Self.key(plan, "jpr:2025-03-03")
        let s1 = try #require(Self.action(plan, containing: j1))
        #expect(s1.kind == .createRecording && s1.members.count == 2 && s1.members.first == j1)
        #expect(s1.evidence.map(\.step) == [.audioPayload])
        #expect(s1.captureDevice == .appleWatch)
        #expect(s1.recordedAt?.source == .mvhd)
        // `mvhd` (whole seconds, stamped at the end) minus the movie duration gives the start to within a second.
        #expect(abs((s1.recordedAt?.date ?? .distantPast).timeIntervalSince(ImportScenario.t1)) < 1.5)

        // Byte-identical Voice Memo: the Voice Memos original wins over the MacWhisper copy.
        let memo = Self.key(plan, "voicememos:file:")
        let s3 = try #require(Self.action(plan, containing: memo))
        #expect(s3.kind == .createRecording && s3.members.first == memo && s3.members.count == 2)
        #expect(s3.evidence.map(\.step) == [.exactBytes])

        // Simultaneous iPhone + Watch captures: two recordings, one capture group.
        let phone = Self.key(plan, "jpr:2025-03-05/14-00-00"), watch = Self.key(plan, "jpr:2025-03-05/14-00-03")
        let a = try #require(Self.action(plan, containing: phone)), b = try #require(Self.action(plan, containing: watch))
        #expect(a.kind == .createRecording && b.kind == .createRecording && a.members.count == 1 && b.members.count == 1)
        #expect(a.captureGroupID != nil && a.captureGroupID == b.captureGroupID)
        #expect(plan.pairs.count == 1)

        // Re-encoded copy with the same duration: a review, never merged.
        let j4 = Self.key(plan, "jpr:2025-03-09")
        #expect(Self.action(plan, containing: j4)?.members.count == 1)
        #expect(plan.reviews.count == 1)
        #expect(plan.reviews.first.map { [$0.a, $0.b].contains(j4) } == true)
        #expect(plan.reviews.first?.decision == .pending)

        // Trimmed copy: overlap recorded, both kept.
        let j5 = Self.key(plan, "jpr:2025-03-11")
        #expect(Self.action(plan, containing: j5)?.members.count == 1)
        #expect(plan.overlaps.count == 1)
        #expect(plan.overlaps.first.map { [$0.a, $0.b].contains(j5) } == true)

        // Silence: two separate recordings, never merged by payload or fingerprint.
        let silentA = Self.key(plan, "jpr:2025-03-13/07"), silentB = Self.key(plan, "jpr:2025-03-13/08")
        #expect(plan.candidate(silentA)?.nearSilent == true)
        #expect(Self.action(plan, containing: silentA)?.members == [silentA])
        #expect(Self.action(plan, containing: silentB)?.members == [silentB])

        // A copy of an existing Afterword recording only donates metadata.
        let existing = "library:\(scenario.existingID.uuidString.lowercased())"
        let merge = try #require(Self.action(plan, containing: existing))
        #expect(merge.kind == .mergeIntoExisting && merge.recordingID == scenario.existingID && merge.newAudioBytes == 0)

        #expect(plan.actions.filter { $0.kind == .createRecording }.count == 10)
        let summary = ImportSummary.make(plan)
        #expect(summary.exactDuplicatesMerged == 2 && summary.payloadDuplicatesMerged == 1)
        #expect(summary.fingerprintReviews == 1 && summary.overlaps == 1 && summary.pairedCaptures == 1)
        #expect(summary.skipped["podcastEpisode"] == 1)
        // The counts-only summary never carries titles or file names.
        let text = summary.renderText()
        for secret in ["Planning call", "Re-encoded", "Trimmed", "Native", "Copy of native", "alpha", "Alex", "original-name"] {
            #expect(!text.contains(secret))
        }
    }

    @Test("Gate 1: interrupted, repeated, and trashed/purged replays — nothing lost, doubled, or resurrected")
    func gate1NothingLostDoubledOrResurrected() async throws {
        let scenario = try ImportScenario()
        let plan = try scenario.plan(batch: "batch-a")

        // Crash after the second recording is saved but before its transcripts and ledger entries.
        var crashing = scenario.committer(plan)
        crashing.crashPoint = .afterSave(2)
        await #expect(throws: ImportCommitError.interrupted("afterSave")) { _ = try await crashing.commit() }

        // Resume: same plan again.
        let resumed = try await scenario.committer(plan).commit()
        #expect(resumed.failures.isEmpty)
        #expect(resumed.resumed == 2 && resumed.created == 8)

        // Every source item is accounted for: one recording, or an explained skip.
        try await Self.assertAccounting(plan, scenario)
        let verification = try await ImportVerifier(plan: plan, repository: scenario.repository, ledger: scenario.ledger).verify()
        #expect(verification.passed, "\(verification.failures)")
        #expect(verification.recordings == 10 && verification.mergedCopies == 3)
        #expect(verification.audioVerified == 11)   // every target, including the existing recording copies merged into
        #expect(verification.skipped.values.reduce(0, +) == 3)
        #expect(verification.transcriptsVerified == 3)   // JPR Apple Speech + two MacWhisper sessions
        let afterFirst = try await scenario.allRecordings()
        #expect(afterFirst.count == 11)   // 10 imports + the existing recording
        let s1 = try #require(afterFirst.first { $0.manifest.origin?.sourceID == "2025-03-03/09-40-12" })
        #expect(Set(s1.transcriptsByEngine.keys) == ["imported.jpr.apple-speech", "imported.macwhisper.parakeet-v3"])
        let mw = try #require(s1.transcriptsByEngine["imported.macwhisper.parakeet-v3"])
        #expect(mw.speakerNames == ["Speaker 1": "Alex"])
        #expect(mw.provenance?.quality == .silver)
        #expect(s1.manifest.origin?.alsoIn == [.macWhisper])
        #expect(s1.manifest.title == "Planning call")
        let existing = try #require(afterFirst.first { $0.id == scenario.existingID })
        #expect(existing.manifest.origin?.alsoIn == [.macWhisper])
        #expect(existing.manifest.title == "Native")

        // Repeat the same commit and a brand-new plan: nothing new, nothing doubled.
        let again = try await scenario.committer(plan).commit()
        #expect(again.created == 0 && again.transcriptsAdded == 0)
        let replan = try scenario.plan(batch: "batch-b")
        #expect(replan.actions.filter { $0.kind == .createRecording }.isEmpty)
        #expect(replan.actions.filter { $0.kind == .alreadyImported }.count == 13)   // 10 originals + 3 merged copies
        _ = try await scenario.committer(replan).commit()
        let afterRepeat = try await scenario.allRecordings()
        #expect(afterRepeat.count == 11)
        let s1Again = try #require(afterRepeat.first { $0.id == s1.id })
        #expect(s1Again.transcriptsByEngine.count == 2)

        // Trash one import, purge another (and its Trash copy) to a tombstone; then a new source offers the purged
        // audio again under another name.
        let trashedID = try #require(afterFirst.first { $0.manifest.origin?.sourceID == "2025-03-09/08-00-00" }?.id)
        let purgedRecording = try #require(afterFirst.first { $0.manifest.origin?.sourceID == "2025-03-11/10-00-00" })
        _ = try await scenario.repository.trashRecording(id: trashedID)
        _ = try await scenario.repository.purgeToTombstone(id: purgedRecording.id)
        let reoffer = scenario.root.appendingPathComponent("Reoffer", isDirectory: true)
        try FileManager.default.createDirectory(at: reoffer, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: plan.candidate("jpr:2025-03-11/10-00-00")!.stagedAudioPath!),
                                         to: reoffer.appendingPathComponent("Renamed.m4a"))
        let extra: [any ImportSourceReader] = [VoiceMemosSource(path: reoffer, stagingDirectory: scenario.staging)]
        let replay = try scenario.plan(batch: "batch-c", extraReaders: extra)
        #expect(Self.action(replay, containing: "jpr:2025-03-09/08-00-00")?.kind == .suppressed)
        #expect(Self.action(replay, containing: "jpr:2025-03-11/10-00-00")?.kind == .suppressed)
        let renamedKey = try #require(replay.candidates.first { $0.descriptor.path == reoffer.path }?.sourceKey)
        #expect(!renamedKey.contains("Renamed"))
        #expect(Self.action(replay, containing: renamedKey)?.kind == .suppressed)
        #expect(replay.actions.filter { $0.kind == .createRecording }.isEmpty)
        _ = try await scenario.committer(replay, extraReaders: extra).commit()

        let final = try await scenario.allRecordings()
        #expect(final.count == 11)
        #expect(final.first { $0.id == trashedID }?.manifest.isTrashed == true)
        #expect(final.first { $0.id == purgedRecording.id }?.manifest.isTombstoned == true)
        #expect(final.filter { $0.manifest.isLive }.count == 9)

        // The ledger only grew, and still accounts for everything after the replays.
        let entries = try scenario.ledger.entries()
        #expect(entries.contains { $0.event == .suppressed && $0.sourceKey == renamedKey })
        // The permanent ledger never stores file names or titles.
        let ledgerText = String(decoding: try Data(contentsOf: scenario.ledger.url), as: UTF8.self)
        for name in ["Renamed", "Memo", "Planning call", "original-name", ".m4a"] {
            #expect(!ledgerText.contains(name))
        }
        try await Self.assertAccounting(replay, scenario)
    }

    @Test("Gate 1: a crash right after reserving an identity resumes with the same recording ID")
    func gate1ResumeAfterReserve() async throws {
        let scenario = try ImportScenario()
        let plan = try scenario.plan(batch: "batch-a")
        var crashing = scenario.committer(plan)
        crashing.crashPoint = .afterReserve(1)
        await #expect(throws: ImportCommitError.interrupted("afterReserve")) { _ = try await crashing.commit() }
        let reserved = try scenario.ledger.entries().filter { $0.event == .reserved }
        #expect(reserved.count == 1)

        let replan = try scenario.plan(batch: "batch-b")
        let resumedAction = try #require(Self.action(replan, containing: reserved[0].sourceKey))
        #expect(resumedAction.kind == .createRecording && resumedAction.recordingID == reserved[0].recordingID)
        let report = try await scenario.committer(replan).commit()
        #expect(report.created == 10 && report.failures.isEmpty)
        #expect(try await scenario.allRecordings().count == 11)
        try await Self.assertAccounting(replan, scenario)
    }

    @Test("Gate 3: a pilot commit uploads nothing, queues no automatic transcription, and never pulls audio to the iPhone")
    func gate3PilotHasNoSideEffects() async throws {
        let scenario = try ImportScenario()
        let plan = try scenario.plan(batch: "pilot")
        _ = try await scenario.committer(plan).commit()
        let recordings = try await scenario.allRecordings()
        let imports = recordings.filter { $0.manifest.isBulkImport }
        #expect(imports.count == 10)

        // Sync double: every record CloudKit would send for the library, through the upload gate.
        let approvals = ImportUploadApprovals.load(libraryRoot: scenario.library)
        let pacer = ImportUploadPacer()
        var uploads = 0
        var importUploads = 0
        let now = Date()
        for recording in recordings {
            var kinds: [ImportUploadGate.RecordKind] = [.recording, .audio(bytes: recording.manifest.audioByteCount)]
            kinds += recording.transcriptsByEngine.values.map { .transcript($0.provenance) }
            for kind in kinds where ImportUploadGate.decide(manifest: recording.manifest, kind: kind, approvals: approvals, pacer: pacer, now: now) == .allow {
                uploads += 1
                if recording.manifest.isBulkImport { importUploads += 1 }
                if case .transcript(let provenance?) = kind, provenance.importBatchID != nil { importUploads += 1 }
            }
        }
        #expect(importUploads == 0)
        #expect(uploads == 2)   // the pre-existing native recording's own metadata and audio

        // Queue double: the hub's automatic lane with auto-transcribe on.
        let queue = try TranscriptionQueuePlanner()
        let live = recordings.filter { $0.manifest.isLive }
        let first = try await queue.nextAttempt(from: live, defaultEngineID: ParakeetModelCatalog.engineID)
        #expect(first?.key.recordingId == scenario.existingID)
        _ = try await queue.markCompleted(attemptId: first!.attemptId)
        let withoutNative = live.filter { $0.id != scenario.existingID }
        #expect(try await queue.nextAttempt(from: withoutNative, defaultEngineID: ParakeetModelCatalog.engineID) == nil)

        // iPhone double: fetch scope is metadata only, and organizing the imports needs no audio at all.
        #expect(!CloudSyncFetchPolicy.zoneNames(forPhone: true).contains(CloudSyncFetchPolicy.audioZoneName))
        let metadataOnly = imports.map { StoredRecording(manifest: $0.manifest, audioURL: nil) }
        let jpr = metadataOnly.filter { LibrarySearch.parse("source:jpr").matchesMetadata($0.manifest) }
        #expect(jpr.count == 7)
        #expect(LibraryGrouping.byMonth(metadataOnly) { $0.manifest }.flatMap(\.rows).count == 9)   // one paired row
    }

    /// Every candidate maps to exactly one recording (committed/merged, present in the library) or to an explained
    /// skip / suppression; no recording is the winner of two source items.
    static func assertAccounting(_ plan: ImportPlan, _ scenario: ImportScenario) async throws {
        let index = ImportLedgerIndex(entries: try scenario.ledger.entries())
        var winners: [UUID: String] = [:]
        for candidate in plan.candidates where !candidate.isExistingRecording {
            let action = try #require(plan.actions.first { $0.members.contains(candidate.sourceKey) })
            if action.kind == .skip {
                #expect(action.skipReason != nil)
                continue
            }
            switch index.state(forSourceKey: candidate.sourceKey) {
            case .committed(let id):
                #expect(try await scenario.repository.manifestState(id: id) != nil)
                #expect(winners[id] == nil, "two source items claim to be the original of one recording")
                winners[id] = candidate.sourceKey
            case .merged(let id):
                #expect(try await scenario.repository.manifestState(id: id) != nil)
            case .suppressed:
                break
            case .reserved, .unknown:
                Issue.record("source item left unaccounted for")
            }
        }
    }
}

@Suite("Import sources and ledger")
struct ImportSourceTests {
    @Test("Ledger: append-only, survives torn last line, rejects corrupt history, indexes states and hashes")
    func ledger() throws {
        let dir = ImportFixtures.tempDirectory("Ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = ImportLedger(url: dir.appendingPathComponent("ledger.jsonl"))
        let id = UUID()
        try ledger.append([ImportLedgerEntry(event: .reserved, batchID: "b", sourceKey: "jpr:x", recordingID: id, originalSHA256: "AA")])
        try ledger.append([ImportLedgerEntry(event: .committed, batchID: "b", sourceKey: "jpr:x", recordingID: id, originalSHA256: "aa")])
        let handle = try FileHandle(forWritingTo: ledger.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"event\":\"comm".utf8))   // torn final line
        try handle.close()
        #expect(try ledger.entries().count == 2)
        // The next append drops the torn, never-fsynced fragment instead of sealing it into history.
        try ledger.append([ImportLedgerEntry(event: .suppressed, batchID: "c", sourceKey: "jpr:x", recordingID: id)])
        #expect(try ledger.entries().count == 3)
        let index = ImportLedgerIndex(entries: try ledger.entries())
        #expect(index.state(forSourceKey: "jpr:x") == .suppressed(id))
        #expect(index.recordings(forHashes: ["aa"]) == [id])
        // A later "committed" can never un-suppress.
        try ledger.append([ImportLedgerEntry(event: .committed, batchID: "d", sourceKey: "jpr:x", recordingID: id)])
        #expect(ImportLedgerIndex(entries: try ledger.entries()).state(forSourceKey: "jpr:x") == .suppressed(id))

        var data = try Data(contentsOf: ledger.url)
        data.insert(contentsOf: Data("garbage\n".utf8), at: 0)
        try data.write(to: ledger.url)
        #expect(throws: ImportLedgerError.corruptLine(1)) { _ = try ledger.entries() }
    }

    @Test("Just Press Record: zip and folder layouts, resource forks skipped, Watch flag, mvhd time zone, transcript")
    func justPressRecordZip() throws {
        let dir = ImportFixtures.tempDirectory("JPR")
        defer { try? FileManager.default.removeItem(at: dir) }
        let content = dir.appendingPathComponent("content", isDirectory: true)
        let recorded = Date(timeIntervalSince1970: 1_741_014_012)   // 2025-03-03 15:00:12 UTC
        try ImportSourceFixtures.writeJPR(root: content, relative: "2025-03-03/10-00-12", samples: ImportFixtures.speechLike(seconds: 20, seed: 11),
                                          watch: true, recordedAt: recorded, words: [(0.1, 0.2, "hello"), (0.5, 0.2, "there")])
        try FileManager.default.createDirectory(at: content.appendingPathComponent("__MACOSX/2025-03-03"), withIntermediateDirectories: true)
        try Data("fork".utf8).write(to: content.appendingPathComponent("__MACOSX/2025-03-03/._10-00-12.m4a"))
        try FileManager.default.createDirectory(at: content.appendingPathComponent("Inbox/x"), withIntermediateDirectories: true)
        try Data().write(to: content.appendingPathComponent("Inbox/x/contents.index"))
        let zip = dir.appendingPathComponent("Just Press Record.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = content
        process.arguments = ["-qr", zip.path, "."]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)

        for source in [JustPressRecordSource(path: zip, stagingDirectory: dir.appendingPathComponent("staging")),
                       JustPressRecordSource(path: content, stagingDirectory: dir.appendingPathComponent("staging2"))] {
            let candidates = try source.candidates()
            #expect(candidates.count == 1)
            let c = try #require(candidates.first)
            #expect(c.sourceKey == "jpr:2025-03-03/10-00-12")
            #expect(c.captureDevice == .appleWatch)
            #expect(c.dateCandidates.first?.source == .mvhd)
            #expect(abs((c.dateCandidates.first?.date ?? .distantPast).timeIntervalSince(recorded)) < 1.5)
            #expect(c.dateCandidates.first?.timeZoneIdentifier == "GMT-0500")
            #expect(c.transcripts.map(\.engineID) == ["imported.jpr.apple-speech"])
            let transcripts = try source.transcripts(for: c, recordingID: UUID())
            #expect(transcripts.first?.plainText == "hello there")
            #expect(transcripts.first?.provenance?.importedFrom == .justPressRecord)
        }
        // The archive itself is untouched.
        #expect(FileManager.default.fileExists(atPath: zip.path))
    }

    @Test("Just Press Record audio under any other name is counted, printed and fails verify; a plan without the count says so")
    func justPressRecordUnlistedAudio() async throws {
        let dir = ImportFixtures.tempDirectory("JPRUnlisted")
        defer { try? FileManager.default.removeItem(at: dir) }
        let content = dir.appendingPathComponent("content", isDirectory: true)
        func add(_ relative: String) throws {
            let url = content.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: url)
        }
        func zip(_ name: String) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            process.currentDirectoryURL = content
            process.arguments = ["-qr", url.path, "."]
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
            return url
        }
        let library = dir.appendingPathComponent("Library", isDirectory: true)
        let staging = dir.appendingPathComponent("staging", isDirectory: true)
        let env = ["AFTERWORD_DATA_DIR": dir.appendingPathComponent("NotThisLibrary").path]
        func plan(_ source: URL, _ batch: String) async -> AfterwordImportCLI.Output {
            await AfterwordImportCLI.run(arguments: ["plan", "--library-root", library.path, "--jpr", source.path,
                                                     "--staging", staging.path, "--batch", batch], environment: env)
        }
        func planURL(_ batch: String) -> URL { staging.appendingPathComponent("\(batch)/plan.json") }
        func verify(_ batch: String) async -> AfterwordImportCLI.Output {
            await AfterwordImportCLI.run(arguments: ["verify", "--plan", planURL(batch).path, "--library-root", library.path], environment: env)
        }

        // Only files the reader lists, forks, and index files: nothing is left out, and the import verifies.
        try ImportSourceFixtures.writeJPR(root: content, relative: "2025-03-03/10-00-12", samples: ImportFixtures.speechLike(seconds: 20, seed: 11),
                                          watch: true, recordedAt: Date(timeIntervalSince1970: 1_741_014_012))
        for ignored in ["__MACOSX/2025-03-03/._Interview.m4a", "2025-03-03/._10-00-12.m4a", "Inbox/x/contents.index"] { try add(ignored) }
        let clean = await plan(try zip("clean.zip"), "clean")
        #expect(clean.stdout.contains("audio files not listed (not imported): 0"))
        let committed = await AfterwordImportCLI.run(arguments: ["commit", "--plan", planURL("clean").path, "--library-root", library.path], environment: env)
        #expect(committed.exitCode == 0)
        let passed = await verify("clean")
        #expect(passed.exitCode == 0 && passed.stdout.contains("PASSED") && passed.stdout.contains("audio files not listed: 0"))

        // A renamed recording, a conflict copy, a renamed day and a wrapper folder are counted, never named.
        for unlisted in ["2025-03-03/Interview.M4A", "2025-03-03/10-00-12 2.m4a", "Lisbon trip/09-00-00.wav", "Old/2025-03-04/09-00-00.m4a"] { try add(unlisted) }
        for (source, batch) in [(try zip("renamed.zip"), "zip"), (content, "folder")] {
            let planned = await plan(source, batch)
            #expect(planned.stdout.contains("audio files not listed (not imported): 4"))
            let saved = try String(contentsOf: planURL(batch), encoding: .utf8)
            for name in ["Interview", "Lisbon", "10-00-12 2"] { #expect(!saved.contains(name) && !planned.stdout.contains(name)) }
            let failed = await verify(batch)
            #expect(failed.exitCode == 1 && failed.stdout.contains("sourceAudioNotListed 4") && !failed.stdout.contains("PASSED"))
        }

        // A plan saved before the count existed still loads and passes, and says how to find out.
        var old = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: planURL("zip"))) as? [String: Any])
        #expect(old.removeValue(forKey: "unlistedAudioFiles") as? Int == 4)
        try JSONSerialization.data(withJSONObject: old).write(to: planURL("zip"))
        let unknown = await verify("zip")
        #expect(unknown.exitCode == 0 && unknown.stdout.contains("not listed: unknown") && unknown.stdout.contains("afterword-import plan"))

        // Every file renamed: nothing can be listed, and that is still counted.
        try FileManager.default.removeItem(at: content)
        try add("Interview.m4a")
        let allRenamed = await plan(try zip("all-renamed.zip"), "all")
        #expect(allRenamed.stdout.contains("audio files not listed (not imported): 1"))
        #expect(await verify("all").exitCode == 1)
    }

    @Test("Voice Memos without privacy access reports 'needs Full Disk Access or an export folder' without hanging")
    func voiceMemosDenied() throws {
        let dir = ImportFixtures.tempDirectory("VM")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.appendingPathComponent("locked").path)
            try? FileManager.default.removeItem(at: dir)
        }
        let locked = dir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let started = Date()
        let planner = ImportPlanner(batchID: "b", readers: [VoiceMemosSource(path: locked, stagingDirectory: dir)],
                                    ledger: ImportLedgerIndex(entries: []), libraryState: { _ in nil }, analysisCache: nil)
        let plan = planner.makePlan()
        #expect(plan.sourceProblems == ["Voice Memos: needs Full Disk Access or an export folder"])
        #expect(Date().timeIntervalSince(started) < 15)
    }

    @Test("Afterword import CLI refuses to commit into the live library and prints counts only")
    func cliSafety() async throws {
        let scenario = try ImportScenario()
        let env = ["AFTERWORD_DATA_DIR": scenario.library.path]
        let planOutput = await AfterwordImportCLI.run(arguments: [
            "plan", "--library-root", scenario.library.path, "--jpr", scenario.jprDir.path,
            "--macwhisper", scenario.snapshotDirectory.path, "--voice-memos", scenario.memosDir.path,
            "--staging", scenario.staging.path, "--batch", "cli-batch"
        ], environment: env)
        #expect(planOutput.exitCode == 0)
        #expect(planOutput.stdout.contains("Possible duplicates needing review: 1"))
        #expect(!planOutput.stdout.contains("Planning call"))
        let planPath = scenario.staging.appendingPathComponent("cli-batch/plan.json").path
        let attributes = try FileManager.default.attributesOfItem(atPath: planPath)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let refused = await AfterwordImportCLI.run(arguments: ["commit", "--plan", planPath, "--library-root", scenario.library.path], environment: env)
        #expect(refused.exitCode == 1 && refused.stderr.contains("refusing"))
        let pending = await AfterwordImportCLI.run(arguments: ["commit", "--plan", planPath, "--library-root", scenario.library.path,
                                                               "--allow-live-library"], environment: env)
        #expect(pending.exitCode == 1 && pending.stderr.contains("need a decision"))
        let decided = await AfterwordImportCLI.run(arguments: ["decide", "--plan", planPath, "all", "keep-both"], environment: env)
        #expect(decided.exitCode == 0)
        let committed = await AfterwordImportCLI.run(arguments: ["commit", "--plan", planPath, "--library-root", scenario.library.path,
                                                                 "--allow-live-library"], environment: env)
        #expect(committed.exitCode == 0 && committed.stdout.contains("\"created\" : 10"))
        let ledger = await AfterwordImportCLI.run(arguments: ["ledger", "--library-root", scenario.library.path], environment: env)
        #expect(ledger.stdout.contains("committed: 10"))
        let verified = await AfterwordImportCLI.run(arguments: ["verify", "--plan", planPath, "--library-root", scenario.library.path], environment: env)
        #expect(verified.exitCode == 0 && verified.stdout.contains("PASSED"))
        // Tamper with one imported file: verification must fail.
        let tampered = try #require(try await scenario.allRecordings().first { $0.manifest.isBulkImport && $0.audioURL != nil })
        let handle = try FileHandle(forWritingTo: tampered.audioURL!)
        try handle.seek(toOffset: 4_000)
        try handle.write(contentsOf: Data([0xA5, 0x5A, 0xC3, 0x3C, 0x0F, 0xF0, 0x99, 0x66]))
        try handle.close()
        let failed = await AfterwordImportCLI.run(arguments: ["verify", "--plan", planPath, "--library-root", scenario.library.path], environment: env)
        #expect(failed.exitCode == 1 && failed.stdout.contains("audioOnDiskMismatch"))
    }
}
#endif
