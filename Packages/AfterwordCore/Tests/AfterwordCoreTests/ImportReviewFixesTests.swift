#if os(macOS)
import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import AfterwordCore

/// Regression tests for the CBT-30 review findings (one per finding; synthetic data only).
@Suite("Import review fixes", .serialized)
struct ImportReviewFixesTests {
    private let folder = TemporaryFolder()
    private var dir: URL { folder.url }

    typealias P = ImportPipelineTests

    static func rekeyed(_ c: ImportCandidate, key: String) -> ImportCandidate {
        var copy = ImportCandidate(
            sourceApp: c.sourceApp, via: c.via, sourceID: key, sourceKey: key, descriptor: c.descriptor,
            stagedAudioPath: c.stagedAudioPath, originalFilename: c.originalFilename, title: c.title,
            captureDevice: c.captureDevice, dateCandidates: c.dateCandidates, localeIdentifier: c.localeIdentifier,
            transcripts: c.transcripts, existingRecordingID: c.existingRecordingID, skipReason: c.skipReason, podcastLike: c.podcastLike
        )
        copy.fileSHA256 = c.fileSHA256
        copy.byteCount = c.byteCount
        copy.durationMs = c.durationMs
        copy.movieDurationMs = c.movieDurationMs
        copy.payloadSHA256 = c.payloadSHA256
        copy.pcmSHA256 = c.pcmSHA256
        copy.nearSilent = c.nearSilent
        return copy
    }

    static func planner(_ readers: [any ImportSourceReader], library: URL, cache: URL?) -> ImportPlanner {
        let layout = RecordingStoreLayout(rootURL: library)
        return ImportPlanner(
            batchID: "b", readers: readers,
            ledger: ImportLedgerIndex(entries: (try? ImportLedger(url: ImportLedger.defaultURL(libraryRoot: library)).entries()) ?? []),
            libraryState: { id in
                guard let data = try? Data(contentsOf: layout.manifestURL(for: id)) else { return nil }
                return try? AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: data)
            },
            analysisCache: cache
        )
    }

    // 1
    @Test("#1 A stale plan (or a ledger-less dry run) can't bring back a trashed import, under any key or proposed ID")
    func staleCommitCannotResurrect() async throws {
        let scenario = try ImportScenario()
        let plan = try scenario.plan(batch: "a")
        _ = try await scenario.committer(plan).commit()
        let j4Key = P.key(plan, "jpr:2025-03-09")
        let j4ID = try #require(P.action(plan, containing: j4Key)?.recordingID)
        _ = try await scenario.repository.trashRecording(id: j4ID)

        // The same plan, committed again after the trash.
        let again = try await scenario.committer(plan).commit()
        #expect(again.created == 0 && again.suppressed >= 1)
        #expect(try await scenario.repository.manifestState(id: j4ID)?.isTrashed == true)

        // A plan made without the ledger: J4's audio under a new key, proposing a fresh ID.
        var stale = plan
        let newKey = "voicememos:file:00000000000000000000000000000000"
        stale.candidates = plan.candidates.map { $0.sourceKey == j4Key ? Self.rekeyed($0, key: newKey) : $0 }
        stale.actions = [ImportAction(
            kind: .createRecording, recordingID: UUID(), members: [newKey], evidence: [], skipReason: nil,
            recordedAt: nil, captureDevice: .appleWatch, durationMs: nil, newAudioBytes: 1
        )]
        stale.reviews = []
        let count = try await scenario.allRecordings().count
        let report = try await scenario.committer(stale).commit()
        #expect(report.created == 0 && report.suppressed == 1)
        #expect(try await scenario.allRecordings().count == count)
    }

    // 3
    @Test("#3 An existing recording without its audio on this Mac doesn't win: a byte-identical copy restores it, and verify checks every target's audio")
    func unverifiedExistingRecording() async throws {
        let scenario = try ImportScenario()
        let layout = RecordingStoreLayout(rootURL: scenario.library)
        let audio = layout.audioURL(for: scenario.existingID, filename: "audio.m4a")
        try FileManager.default.removeItem(at: audio)
        let plan = try scenario.plan(batch: "a")
        let merge = try #require(plan.actions.first { $0.recordingID == scenario.existingID })
        #expect(merge.kind == .mergeIntoExisting)
        #expect(merge.repairAudioFrom?.hasPrefix("macwhisper:session:") == true)
        let report = try await scenario.committer(plan).commit()
        #expect(report.audioRepaired == 1 && report.failures.isEmpty)
        #expect(try await scenario.repository.loadRecording(id: scenario.existingID)?.audioURL != nil)
        let verified = try await ImportVerifier(plan: plan, repository: scenario.repository, ledger: scenario.ledger).verify()
        #expect(verified.passed, "\(verified.failures)")

        // Audio gone from a target after the import: verify must fail.
        try FileManager.default.removeItem(at: audio)
        let failed = try await ImportVerifier(plan: plan, repository: scenario.repository, ledger: scenario.ledger).verify()
        #expect(failed.failures["audioMissing"] == 1)
    }

    // 4
    @Test("#4 Same mdat but a different playable duration (edit list) is never auto-merged")
    func samePayloadDifferentDuration() throws {
        let folder = dir.appendingPathComponent("export", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let raw = try ImportFixtures.writeM4A(ImportFixtures.speechLike(seconds: 40, seed: 31), to: dir.appendingPathComponent("raw.m4a"))
        let when = Date(timeIntervalSince1970: 1_760_000_000)
        try ImportFixtures.rewrap(raw, to: folder.appendingPathComponent("a.m4a"), creationTime: when)
        try ImportFixtures.rewrap(raw, to: folder.appendingPathComponent("b.m4a"), creationTime: when.addingTimeInterval(60))
        try Self.setMovieDuration(of: folder.appendingPathComponent("b.m4a"), fraction: 0.5)
        let plan = Self.planner([VoiceMemosSource(path: folder, stagingDirectory: dir)], library: dir.appendingPathComponent("lib"), cache: nil).makePlan()
        let creates = plan.actions.filter { $0.kind == .createRecording }
        #expect(creates.count == 2)
        #expect(creates.allSatisfy { $0.members.count == 1 })
        #expect(plan.candidates.map(\.payloadSHA256).allSatisfy { $0 == plan.candidates.first?.payloadSHA256 })
    }

    static func setMovieDuration(of url: URL, fraction: Double) throws {
        var data = try Data(contentsOf: url)
        let range = try #require(data.range(of: Data("mvhd".utf8)))
        let v = range.upperBound
        if data[v] == 0 {
            let at = v + 16
            let duration = data[at..<(at + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            var newValue = UInt32(Double(duration) * fraction).bigEndian
            withUnsafeBytes(of: &newValue) { data.replaceSubrange(at..<(at + 4), with: $0) }
        } else {
            let at = v + 28
            let duration = data[at..<(at + 8)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            var newValue = UInt64(Double(duration) * fraction).bigEndian
            withUnsafeBytes(of: &newValue) { data.replaceSubrange(at..<(at + 8), with: $0) }
        }
        try data.write(to: url)
    }

    static func ordinal(of key: String, in plan: ImportPlan) -> Int {
        plan.actions.filter { $0.kind == .createRecording }.firstIndex { $0.members.contains(key) }! + 1
    }

    // 5
    @Test("#5 Re-planning after a reservation never suppresses the reserved item's copies")
    func reservationDoesNotSuppressDonors() async throws {
        let scenario = try ImportScenario()
        let plan = try scenario.plan(batch: "a")
        let j1 = P.key(plan, "jpr:2025-03-03")
        let m1 = try #require(P.action(plan, containing: j1)?.members.dropFirst().first)
        var crashing = scenario.committer(plan)
        crashing.crashPoint = .afterReserve(Self.ordinal(of: j1, in: plan))
        await #expect(throws: ImportCommitError.self) { _ = try await crashing.commit() }

        let replan = try scenario.plan(batch: "b")
        #expect(replan.actions.filter { $0.kind == .suppressed }.isEmpty)
        let resumed = try #require(P.action(replan, containing: j1))
        #expect(resumed.kind == .createRecording && resumed.members.contains(m1))
    }

    @Test("A recording deleted before its batch finalized it stays deleted when the same audio comes back under another key")
    func deletedReservationSuppressesItsAudio() async throws {
        let scenario = try ImportScenario()
        let plan = try scenario.plan(batch: "a")
        let j4Key = P.key(plan, "jpr:2025-03-09")
        var crashing = scenario.committer(plan)
        crashing.crashPoint = .afterSave(Self.ordinal(of: j4Key, in: plan))
        await #expect(throws: ImportCommitError.self) { _ = try await crashing.commit() }
        let j4ID = try #require(P.action(plan, containing: j4Key)?.recordingID)
        let index = ImportLedgerIndex(entries: try scenario.ledger.entries())
        #expect(index.reservedID(forSourceKey: j4Key) == j4ID)

        // The same audio under a new key, proposing a fresh ID.
        let newKey = "voicememos:file:00000000000000000000000000000000"
        let copy = Self.rekeyed(try #require(plan.candidate(j4Key)), key: newKey)
        var stale = plan
        stale.candidates = [copy]
        stale.actions = [ImportAction(
            kind: .createRecording, recordingID: UUID(), members: [newKey], evidence: [], skipReason: nil,
            recordedAt: nil, captureDevice: .appleWatch, durationMs: nil, newAudioBytes: 1
        )]
        stale.reviews = []

        // Reserved and live, or never saved at all: not a deletion.
        #expect(Self.planner([], library: scenario.library, cache: nil).ledgerDecision(for: copy) == nil)

        _ = try await scenario.repository.purgeToTombstone(id: j4ID)
        let decision = try #require(Self.planner([], library: scenario.library, cache: nil).ledgerDecision(for: copy))
        #expect(decision.kind == .suppressed && decision.recordingID == j4ID)
        let count = try await scenario.allRecordings().count
        let report = try await scenario.committer(stale).commit()
        #expect(report.created == 0 && report.suppressed == 1)
        #expect(try await scenario.allRecordings().count == count)
    }

    // 6
    @Test("#6 Re-planning after the manifest was saved but before transcripts resumes and completes every attachment")
    func resumeCompletesAttachments() async throws {
        let scenario = try ImportScenario()
        let plan = try scenario.plan(batch: "a")
        let j1 = P.key(plan, "jpr:2025-03-03")
        var crashing = scenario.committer(plan)
        crashing.crashPoint = .afterSave(Self.ordinal(of: j1, in: plan))
        await #expect(throws: ImportCommitError.self) { _ = try await crashing.commit() }
        let id = try #require(P.action(plan, containing: j1)?.recordingID)
        #expect(try await scenario.repository.loadRecording(id: id)?.transcriptsByEngine.isEmpty == true)

        let replan = try scenario.plan(batch: "b")
        let action = try #require(P.action(replan, containing: j1))
        #expect(action.kind == .createRecording && action.recordingID == id)
        let report = try await scenario.committer(replan).commit()
        #expect(report.resumed == 1 && report.failures.isEmpty)
        #expect(try await scenario.repository.loadRecording(id: id)?.transcriptsByEngine.count == 2)
        let verified = try await ImportVerifier(plan: replan, repository: scenario.repository, ledger: scenario.ledger).verify()
        #expect(verified.passed, "\(verified.failures)")
    }

    // 7
    @Test("#7 Voice Memo exports with the same file name are separate items, keyed by content, never by name")
    func exportNameCollisions() throws {
        var readers: [any ImportSourceReader] = []
        for (n, seed) in [(1, UInt64(41)), (2, UInt64(42))] {
            let folder = dir.appendingPathComponent("export\(n)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try ImportFixtures.writeM4A(ImportFixtures.speechLike(seconds: 25, seed: seed), to: folder.appendingPathComponent("New Recording.m4a"))
            readers.append(VoiceMemosSource(path: folder, stagingDirectory: dir))
        }
        let plan = Self.planner(readers, library: dir.appendingPathComponent("lib"), cache: nil).makePlan()
        let keys = plan.candidates.map(\.sourceKey)
        #expect(Set(keys).count == 2)
        #expect(keys.allSatisfy { !$0.contains("New Recording") && $0.hasPrefix("voicememos:file:") })
        #expect(plan.actions.filter { $0.kind == .createRecording }.count == 2)
    }

    // 8
    @Test("#8 A MacWhisper Voice Memo is a duplicate only of a live session holding identical bytes")
    func macWhisperMemoDuplicates() throws {
        let snapshot = try ImportSourceFixtures.MacWhisperSnapshot(directory: dir.appendingPathComponent("snap"))
        let t = Date(timeIntervalSince1970: 1_770_000_000)
        func audio(_ seed: UInt64) throws -> URL {
            try ImportFixtures.writeM4A(ImportFixtures.speechLike(seconds: 15, seed: seed), to: dir.appendingPathComponent("\(seed).m4a"))
        }
        let dead = UUID(), different = UUID(), same = UUID()
        let deadAudio = try audio(51), differentAudio = try audio(52), sameAudio = try audio(53)
        try snapshot.addVoiceMemo(id: dead, audio: deadAudio, created: t, title: "x")
        try snapshot.addSession(audio: deadAudio, created: t, title: nil, voiceMemoID: dead, deleted: true)
        try snapshot.addVoiceMemo(id: different, audio: differentAudio, created: t, title: "y")
        let rewrapped = dir.appendingPathComponent("rewrapped.m4a")
        try ImportFixtures.rewrap(differentAudio, to: rewrapped, creationTime: t.addingTimeInterval(9))
        try snapshot.addSession(audio: rewrapped, created: t, title: nil, voiceMemoID: different)
        try snapshot.addVoiceMemo(id: same, audio: sameAudio, created: t, title: "z")
        try snapshot.addSession(audio: sameAudio, created: t, title: nil, voiceMemoID: same)
        let candidates = try MacWhisperSource(snapshotDirectory: snapshot.directory).candidates()
        func memo(_ id: UUID) -> ImportCandidate? { candidates.first { $0.sourceID == "voicememo:\(id.uuidString.lowercased())" } }
        #expect(memo(dead)?.skipReason == nil && memo(dead)?.stagedAudioPath != nil)
        #expect(memo(different)?.skipReason == nil)
        #expect(memo(same)?.skipReason == .sourceDuplicateCopy)
    }

    // 9
    @Test("#9 Saving a manifest that merely lacks v3 fields never clears them in CloudKit")
    func cloudFieldsNotCleared() {
        let t = Date(timeIntervalSince1970: 1_790_000_000)
        let legacy = RecordingManifest(id: UUID(), createdAt: t, sourceDevice: .iPhone, audioFilename: "audio.aac",
                                       durationMs: 1, audioByteCount: 1, audioSHA256: ImportModelTests.sha)
        let kept = ManifestV3CloudUpdates.updates(for: legacy, storedTagsModifiedAt: t)
        #expect(kept == ManifestV3CloudUpdates())   // every field: keep

        let cleared = legacy.withTags(["a"], modifiedAt: t.addingTimeInterval(10)).withTags([], modifiedAt: t.addingTimeInterval(20))
        #expect(ManifestV3CloudUpdates.updates(for: cleared, storedTagsModifiedAt: t.addingTimeInterval(10)).tags == .clear)
        #expect(ManifestV3CloudUpdates.updates(for: cleared, storedTagsModifiedAt: t.addingTimeInterval(30)).tags == .keep)

        let tagged = legacy.withTags(["work"], modifiedAt: t)
        #expect(ManifestV3CloudUpdates.updates(for: tagged, storedTagsModifiedAt: nil).tags == .set(["work"]))
        let tombstone = ManifestV3CloudUpdates.updates(for: tagged.strippedTombstone(deletedAt: t), storedTagsModifiedAt: t)
        #expect(tombstone.tags == .clear && tombstone.origin == .clear)
    }

    // 10
    @Test("#10 commit and approve-upload signal a running app, which reconciles without a relaunch")
    func changeSignal() async throws {
        let fired = Mutex(0)
        let watcher = ImportLibraryChangeWatcher(libraryRoot: dir) { fired.withLock { $0 += 1 } }
        watcher.start()
        defer { watcher.stop() }
        let before = ImportLibraryChangeSignal.token(libraryRoot: dir)
        let output = await AfterwordImportCLI.run(arguments: ["approve-upload", "--library-root", dir.path, "batch-x"],
                                                  environment: ["AFTERWORD_DATA_DIR": dir.path])
        #expect(output.exitCode == 0)
        #expect(ImportLibraryChangeSignal.token(libraryRoot: dir) != before)
        let deadline = Date().addingTimeInterval(5)
        while fired.withLock({ $0 }) == 0 && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(fired.withLock { $0 } == 1)
    }

    // 11
    @Test("#11 Merging a review into an existing recording works, or fails loudly — never silently keeps both")
    func reviewMergeIntoExisting() throws {
        let descriptor = ImportSourceDescriptor(kind: .afterwordLibrary, path: "/lib")
        let existingID = UUID()
        var existing = ImportCandidate(sourceApp: .afterword, sourceID: "e", sourceKey: "library:e", descriptor: descriptor,
                                       stagedAudioPath: nil, existingRecordingID: existingID)
        existing.audioVerified = true
        let incoming = ImportCandidate(sourceApp: .macWhisper, via: .macWhisper, sourceID: "session:x", descriptor: descriptor, stagedAudioPath: nil)
        let comparison = AcousticComparison(offsetSeconds: 0, similarity: 0.8, envelopeCorrelation: 0.99, overlapSeconds: 60,
                                            coverageA: 1, coverageB: 1, comparedFrames: 1_000)
        func plan(_ e: ImportCandidate) -> ImportPlan {
            ImportPlan(
                version: ImportPlan.currentVersion, batchID: "b", createdAt: Date(), options: ImportPlanOptions(), sources: [],
                candidates: [e, incoming],
                actions: [ImportAction(kind: .createRecording, recordingID: UUID(), members: [incoming.sourceKey], evidence: [],
                                       skipReason: nil, recordedAt: nil, captureDevice: .unknown, durationMs: nil, newAudioBytes: 9)],
                reviews: [ImportReview(id: "review-1", a: e.sourceKey, b: incoming.sourceKey, comparison: comparison,
                                       durationDeltaSeconds: 0, dateDeltaHours: 1, decision: .merge)],
                overlaps: [], pairs: [], sourceProblems: []
            )
        }
        let resolved = try ImportReviewResolution.resolve(plan(existing))
        #expect(resolved.count == 1)
        #expect(resolved[0].kind == .mergeIntoExisting && resolved[0].recordingID == existingID)
        #expect(resolved[0].members == [existing.sourceKey, incoming.sourceKey] && resolved[0].newAudioBytes == 0)

        var unverified = existing
        unverified.audioVerified = false
        #expect(throws: ImportReviewError.self) { _ = try ImportReviewResolution.resolve(plan(unverified)) }
    }

    // 12
    @Test("#12 Bulk actions only touch the visible part of a selection")
    func actionableSelection() {
        let a = UUID(), b = UUID(), hidden = UUID()
        #expect(LibrarySelection.actionable([a, b, hidden], visible: [b, a]) == [a, b])
        #expect(LibrarySelection.actionable([hidden], visible: [a]).isEmpty)
    }

    // 13
    @Test("#13 verify checks transcript completeness and cross-checks every date source")
    func strictVerification() async throws {
        let scenario = try ImportScenario()
        let plan = try scenario.plan(batch: "a")
        _ = try await scenario.committer(plan).commit()
        let id = try #require(P.action(plan, containing: P.key(plan, "jpr:2025-03-03"))?.recordingID)
        let stored = try #require(try await scenario.repository.loadRecording(id: id))
        let mw = try #require(stored.transcriptsByEngine["imported.macwhisper.parakeet-v3"])
        let layout = RecordingStoreLayout(rootURL: scenario.library)

        let trimmed = Transcript(recordingId: id, engine: mw.engine, model: mw.model, localeIdentifier: mw.localeIdentifier,
                                 completedAt: mw.completedAt, segments: Array(mw.segments.dropLast()), speakerNames: mw.speakerNames,
                                 provenance: mw.provenance)
        try AfterwordJSONCoding.makeEncoder().encode(trimmed).write(to: layout.transcriptURL(for: id, engineKey: mw.engine))
        let incomplete = try await ImportVerifier(plan: plan, repository: scenario.repository, ledger: scenario.ledger).verify()
        #expect(incomplete.failures["transcriptIncomplete"] == 1)

        let unnamed = Transcript(recordingId: id, engine: mw.engine, model: mw.model, localeIdentifier: mw.localeIdentifier,
                                 completedAt: mw.completedAt, segments: mw.segments, speakerNames: nil, provenance: mw.provenance)
        try AfterwordJSONCoding.makeEncoder().encode(unnamed).write(to: layout.transcriptURL(for: id, engineKey: mw.engine))
        let speakers = try await ImportVerifier(plan: plan, repository: scenario.repository, ledger: scenario.ledger).verify()
        #expect(speakers.failures["transcriptSpeakersMismatch"] == 1)

        // A name taken off in the app is no loss; a recording deleted for good, and a source never read, are said so.
        try AfterwordJSONCoding.makeEncoder().encode(mw.renamingSpeaker("Speaker 1", to: nil)).write(to: layout.transcriptURL(for: id, engineKey: mw.engine))
        let purged = try #require(P.action(plan, containing: "jpr:2025-03-11/10-00-00")?.recordingID)
        _ = try await scenario.repository.purgeToTombstone(id: purged)
        var partial = plan
        partial.sourceProblems = ["Voice Memos: needs Full Disk Access"]
        let later = try await ImportVerifier(plan: partial, repository: scenario.repository, ledger: scenario.ledger).verify()
        #expect(later.passed && later.deletedSinceImport == 1 && later.recordings == 9, "\(later.failures)")
        #expect(later.renderText().contains("Voice Memos: needs Full Disk Access (keep these sources)"))

        // Date evidence: a JPR folder time that no whole UTC offset explains is flagged.
        let start = Date(timeIntervalSince1970: 1_741_000_000)
        var odd = ImportCandidate(sourceApp: .justPressRecord, sourceID: "x", descriptor: ImportSourceDescriptor(kind: .justPressRecord, path: "/"),
                                  stagedAudioPath: nil, dateCandidates: [RecordedAtCandidate(date: start, source: .mvhd),
                                                                         RecordedAtCandidate(date: start.addingTimeInterval(5_000), source: .jprFolder)])
        odd.durationMs = 60_000
        #expect(ImportVerifier.dateEvidenceProblem(odd) == "dateEvidenceDisagrees.jprOffset")
        var memo = odd
        memo = ImportCandidate(sourceApp: .voiceMemos, sourceID: "y", descriptor: odd.descriptor, stagedAudioPath: nil,
                               dateCandidates: [RecordedAtCandidate(date: start, source: .mvhd),
                                                RecordedAtCandidate(date: start.addingTimeInterval(9 * 3_600), source: .voiceMemos)])
        #expect(ImportVerifier.dateEvidenceProblem(memo) == "dateEvidenceDisagrees.voiceMemos")
        let fine = ImportCandidate(sourceApp: .voiceMemos, sourceID: "z", descriptor: odd.descriptor, stagedAudioPath: nil,
                                   dateCandidates: [RecordedAtCandidate(date: start, source: .mvhd),
                                                    RecordedAtCandidate(date: start.addingTimeInterval(5 * 3_600), source: .voiceMemos),
                                                    RecordedAtCandidate(date: start.addingTimeInterval(30 * 86_400), source: .macWhisperSession)])
        #expect(ImportVerifier.dateEvidenceProblem(fine) == nil)
    }

    // 14
    @Test("#14 A commit with any failure exits non-zero with a clear summary")
    func failedCommitExitCode() async throws {
        let scenario = try ImportScenario()
        let env = ["AFTERWORD_DATA_DIR": scenario.library.path]
        let planned = await AfterwordImportCLI.run(arguments: [
            "plan", "--library-root", scenario.library.path, "--jpr", scenario.jprDir.path,
            "--staging", scenario.staging.path, "--batch", "fail-batch"
        ], environment: env)
        #expect(planned.exitCode == 0)
        // The source changes after planning: its staged copy no longer matches the analyzed bytes.
        let jpr = scenario.jprDir.appendingPathComponent("2025-03-09/08-00-00.m4a")
        let handle = try FileHandle(forWritingTo: jpr)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([1, 2, 3]))
        try handle.close()
        let planPath = scenario.staging.appendingPathComponent("fail-batch/plan.json").path
        let committed = await AfterwordImportCLI.run(arguments: [
            "commit", "--plan", planPath, "--library-root", scenario.library.path, "--allow-live-library", "--keep-pending-as-both"
        ], environment: env)
        #expect(committed.exitCode == 1)
        #expect(committed.stderr.contains("FAILED") && committed.stderr.contains("staging.hashMismatch"))
    }

    // 15
    @Test("#15 A paired capture is reachable from its partner")
    func pairedCapturesReachable() {
        let group = UUID(), t = Date()
        func m(_ device: CaptureDevice, _ g: UUID?) -> RecordingManifest {
            RecordingManifest(id: UUID(), createdAt: t, sourceDevice: .mac, audioFilename: "audio.m4a", durationMs: 1, audioByteCount: 1,
                              audioSHA256: ImportModelTests.sha, origin: RecordingOrigin(app: .justPressRecord, captureDevice: device),
                              captureGroupID: g)
        }
        let watch = m(.appleWatch, group), phone = m(.iPhone, group), other = m(.iPhone, nil)
        let paired = LibraryGrouping.pairedCaptures(of: phone, in: [watch, phone, other]) { $0 }
        #expect(paired.map(\.id) == [watch.id])
        #expect(LibraryGrouping.pairedCaptures(of: other, in: [watch, phone, other]) { $0 }.isEmpty)
    }
}
#endif
