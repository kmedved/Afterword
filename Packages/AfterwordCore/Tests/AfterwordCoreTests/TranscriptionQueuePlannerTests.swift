import Foundation
import Testing
@testable import AfterwordCore

@Suite("Persisted Mac Transcription Queue Planner")
struct TranscriptionQueuePlannerTests {
    private let folder = TemporaryFolder()
    private var stateURL: URL { folder.url.appendingPathComponent("queue-state.json") }

    private func makeRecording(
        id: UUID = UUID(),
        createdAtOffset: TimeInterval,
        hasAudio: Bool = true,
        transcribedEngines: [String] = []
    ) -> StoredRecording {
        let manifest = RecordingManifest(
            id: id,
            createdAt: Date(timeIntervalSince1970: 1_796_060_000 + createdAtOffset),
            sourceDevice: .appleWatch,
            audioFilename: "audio.aac",
            durationMs: 10_000,
            audioByteCount: 2_048,
            audioSHA256: AudioDigest.sha256Hex(data: Data("audio-\(id)".utf8)),
            localeIdentifier: "en_US"
        )
        let audioURL = hasAudio ? URL(fileURLWithPath: "/tmp/\(id.uuidString)/audio.aac") : nil
        var txByEngine: [String: Transcript] = [:]
        for engine in transcribedEngines {
            txByEngine[engine] = Transcript(
                recordingId: id,
                engine: engine,
                localeIdentifier: "en_US",
                completedAt: Date(),
                segments: [TranscriptSegment(startMs: 0, endMs: 10_000, text: "Done by \(engine)")]
            )
        }
        return StoredRecording(manifest: manifest, audioURL: audioURL, transcriptsByEngine: txByEngine)
    }

    @Test("Schedules oldest live recording per engine serially and fences stale completions by attemptId")
    func serialOrderingAndAttemptFencing() async throws {
        let missingAudio = makeRecording(createdAtOffset: 0, hasAudio: false)
        let doneApple = makeRecording(createdAtOffset: 5, hasAudio: true, transcribedEngines: ["apple-speech"])
        let olderReady = makeRecording(createdAtOffset: 10, hasAudio: true)
        let newerReady = makeRecording(createdAtOffset: 20, hasAudio: true)

        let planner = try TranscriptionQueuePlanner(stateFileURL: stateURL)
        let first = try await planner.nextAttempt(
            from: [newerReady, missingAudio, doneApple, olderReady],
            defaultEngineID: "apple-speech"
        )
        #expect(first?.key == TranscriptionJobKey(recordingId: olderReady.id, engineId: "apple-speech"))
        #expect(try await planner.nextAttempt(from: [newerReady, olderReady], defaultEngineID: "apple-speech") == nil)

        // Delete active recording -> cancels attempt; stale completion must be ignored
        let cancelledId = try await planner.handleRecordingRemoved(recordingId: olderReady.id)
        #expect(cancelledId == first?.attemptId)
        #expect(try await planner.markCompleted(attemptId: first!.attemptId) == false)

        // Next ready recording runs; switching default engine to WhisperKit picks up `doneApple` too
        let second = try await planner.nextAttempt(from: [doneApple, newerReady], defaultEngineID: "whisperkit")
        #expect(second?.key == TranscriptionJobKey(recordingId: doneApple.id, engineId: "whisperkit"))
    }

    @Test("Persisted crash-loop guard stops automatic retries after two interrupted launches")
    func crashLoopGuardPersistsAcrossLaunches() async throws {
        let rec = makeRecording(createdAtOffset: 10, hasAudio: true)
        let key = TranscriptionJobKey(recordingId: rec.id, engineId: "whisperkit")

        // Launch 1: starts job and "crashes" (never calls markCompleted)
        let planner1 = try TranscriptionQueuePlanner(stateFileURL: stateURL, maxCrashAttempts: 2)
        let attempt1 = try await planner1.nextAttempt(from: [rec], defaultEngineID: "whisperkit")
        #expect(attempt1 != nil)

        // Launch 2: recovers from crash #1 (count = 1), still allows retry #2, then "crashes" again
        let planner2 = try TranscriptionQueuePlanner(stateFileURL: stateURL, maxCrashAttempts: 2)
        let interrupted1 = try await planner2.recoverFromInterruptedLaunch()
        #expect(interrupted1?.attemptId == attempt1?.attemptId)
        #expect(await planner2.crashCount(for: key) == 1)
        #expect(await planner2.failure(for: key) == nil)

        let attempt2 = try await planner2.nextAttempt(from: [rec], defaultEngineID: "whisperkit")
        #expect(attempt2 != nil)

        // Launch 3: recovers from crash #2 (count = 2 >= maxCrashAttempts) -> marks failed, halts loop
        let planner3 = try TranscriptionQueuePlanner(stateFileURL: stateURL, maxCrashAttempts: 2)
        _ = try await planner3.recoverFromInterruptedLaunch()
        let failure = try #require(await planner3.failure(for: key))
        #expect(failure.kind == .crashedRepeatedly)
        #expect(await planner3.allFailures() == [failure])
        let failedSnapshot = await planner3.snapshot()
        #expect(failedSnapshot == TranscriptionQueueSnapshot(
            failures: [failure],
            crashCounts: [.init(key: key, count: 2)]
        ))
        #expect(try await planner3.nextAttempt(from: [rec], defaultEngineID: "whisperkit") == nil)

        // Explicit manual retry clears crash count and failure
        let now = Date(timeIntervalSince1970: 1_796_060_000)
        try await planner3.requestRetry(recordingId: rec.id, engineId: "whisperkit", localeIdentifier: "es_ES", now: now)
        let pending = PendingManualRetry(key: key, localeIdentifier: "es_ES", requestedAt: now)
        #expect(await planner3.pendingManualRetries() == [pending])
        #expect(await planner3.snapshot() == TranscriptionQueueSnapshot(manualRetries: [pending]))
        let manual = try await planner3.nextAttempt(from: [rec], defaultEngineID: "whisperkit")
        #expect(manual?.isManualRetry == true)
        #expect(manual?.localeIdentifier == "es_ES")
        #expect(await planner3.snapshot() == TranscriptionQueueSnapshot(inFlightAttempt: manual))
    }

    @Test("A crash that can't be saved at launch keeps the job from running, and still counts once it can")
    func unsavedCrashStillCounts() async throws {
        let rec = makeRecording(createdAtOffset: 10, hasAudio: true)
        let key = TranscriptionJobKey(recordingId: rec.id, engineId: "cohere")
        let folder = stateURL.deletingLastPathComponent().path
        func refuseWrites(_ refused: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: refused ? 0o500 : 0o700], ofItemAtPath: folder)
        }
        defer { try? refuseWrites(false) }

        for crash in 1...2 {
            let running = try TranscriptionQueuePlanner(stateFileURL: stateURL)
            #expect(try await running.nextAttempt(from: [rec], defaultEngineID: "cohere") != nil)

            let relaunched = try TranscriptionQueuePlanner(stateFileURL: stateURL)
            try refuseWrites(true)
            await #expect(throws: (any Error).self) { try await relaunched.recoverFromInterruptedLaunch() }
            // What the worker does before each job, and a normal quit: neither lets go of it uncounted.
            await #expect(throws: (any Error).self) { try await relaunched.releaseActiveAttemptForGracefulShutdown() }
            #expect(try await relaunched.nextAttempt(from: [rec], defaultEngineID: "cohere") == nil)
            try refuseWrites(false)
            try await relaunched.releaseActiveAttemptForGracefulShutdown()
            #expect(await relaunched.crashCount(for: key) == crash)
            #expect(await relaunched.activeAttempt() == nil)
        }

        let guarded = try TranscriptionQueuePlanner(stateFileURL: stateURL)
        #expect(await guarded.failure(for: key)?.kind == .crashedRepeatedly)
        #expect(try await guarded.nextAttempt(from: [rec], defaultEngineID: "cohere") == nil)
        // One started since then isn't a crash, whenever recovery is tried again.
        let other = try #require(await guarded.nextAttempt(from: [makeRecording(createdAtOffset: 20, hasAudio: true)], defaultEngineID: "cohere"))
        #expect(try await guarded.recoverFromInterruptedLaunch() == nil)
        #expect(await guarded.activeAttempt() == other)
    }

    @Test("Manual retry requested while audio is still downloading waits instead of being dropped")
    func manualRetryWaitsForAudioDownload() async throws {
        let id = UUID()
        let downloading = makeRecording(id: id, createdAtOffset: 10, hasAudio: false)
        let downloaded = makeRecording(id: id, createdAtOffset: 10, hasAudio: true)

        let planner = try TranscriptionQueuePlanner(stateFileURL: stateURL)
        try await planner.requestRetry(recordingId: id, engineId: "whisperkit", localeIdentifier: "fr_FR")

        // Audio not local yet: returns nil without discarding the retry
        #expect(try await planner.nextAttempt(from: [downloading], defaultEngineID: "apple-speech") == nil)

        // Once audio arrives, the waiting manual retry runs immediately
        let attempt = try await planner.nextAttempt(from: [downloaded], defaultEngineID: "apple-speech")
        #expect(attempt?.key == TranscriptionJobKey(recordingId: id, engineId: "whisperkit"))
        #expect(attempt?.localeIdentifier == "fr_FR")
        #expect(attempt?.isManualRetry == true)
    }

    @Test("Auto-transcribe off skips automatic jobs while running manual retries, and graceful quit does not penalize crashes")
    func manualOnlyModeAndGracefulShutdown() async throws {
        let rec = makeRecording(createdAtOffset: 10, hasAudio: true)
        let key = TranscriptionJobKey(recordingId: rec.id, engineId: "apple-speech")
        let planner = try TranscriptionQueuePlanner(stateFileURL: stateURL, maxCrashAttempts: 2)

        // With includeAutomatic == false, automatic transcription does not run
        #expect(try await planner.nextAttempt(from: [rec], defaultEngineID: "apple-speech", includeAutomatic: false) == nil)

        // Explicit manual retry STILL runs even with includeAutomatic == false
        try await planner.requestRetry(recordingId: rec.id, engineId: "apple-speech")
        let attempt = try await planner.nextAttempt(from: [rec], defaultEngineID: "apple-speech", includeAutomatic: false)
        #expect(attempt?.isManualRetry == true)

        // Graceful shutdown releases active attempt and re-queues manual retry without incrementing crash count
        try await planner.releaseActiveAttemptForGracefulShutdown()
        #expect(await planner.crashCount(for: key) == 0)
        #expect(await planner.activeAttempt() == nil)

        let reopened = try TranscriptionQueuePlanner(stateFileURL: stateURL, maxCrashAttempts: 2)
        #expect(try await reopened.recoverFromInterruptedLaunch() == nil)
        #expect(await reopened.crashCount(for: key) == 0)
        let resumed = try await reopened.nextAttempt(from: [rec], defaultEngineID: "apple-speech", includeAutomatic: false)
        #expect(resumed?.isManualRetry == true)
    }

    @Test("Interrupted manual retries re-queue once before hitting crash-loop guard, and attempt-fenced release preserves retries")
    func interruptedManualRetryAndAttemptFencedRelease() async throws {
        let rec = makeRecording(createdAtOffset: 10, hasAudio: true)
        let key = TranscriptionJobKey(recordingId: rec.id, engineId: "parakeet")

        let planner1 = try TranscriptionQueuePlanner(stateFileURL: stateURL, maxCrashAttempts: 2)
        try await planner1.requestRetry(recordingId: rec.id, engineId: "parakeet", localeIdentifier: nil)
        let attempt1 = try #require(await planner1.nextAttempt(from: [rec], defaultEngineID: "parakeet", includeAutomatic: false))
        // Explicit Automatic (nil) stays nil rather than forcing recording manifest locale
        #expect(attempt1.localeIdentifier == nil)

        // Wrong attemptId is ignored; matching attemptId releases cleanly without incrementing crash count
        #expect(try await planner1.releaseActiveAttempt(attemptId: UUID()) == false)
        #expect(try await planner1.releaseActiveAttempt(attemptId: attempt1.attemptId) == true)
        #expect(await planner1.crashCount(for: key) == 0)

        let attempt2 = try #require(await planner1.nextAttempt(from: [rec], defaultEngineID: "parakeet", includeAutomatic: false))

        // Crash #1 on manual retry -> recovers AND re-queues manual retry for foreground/next launch
        let planner2 = try TranscriptionQueuePlanner(stateFileURL: stateURL, maxCrashAttempts: 2)
        let interrupted1 = try await planner2.recoverFromInterruptedLaunch()
        #expect(interrupted1?.attemptId == attempt2.attemptId)
        #expect(await planner2.crashCount(for: key) == 1)
        let attempt3 = try #require(await planner2.nextAttempt(from: [rec], defaultEngineID: "parakeet", includeAutomatic: false))
        #expect(attempt3.isManualRetry == true)

        // Crash #2 -> stops retry loop and records crashedRepeatedly failure
        let planner3 = try TranscriptionQueuePlanner(stateFileURL: stateURL, maxCrashAttempts: 2)
        _ = try await planner3.recoverFromInterruptedLaunch()
        #expect(await planner3.failure(for: key)?.kind == .crashedRepeatedly)
        #expect(try await planner3.nextAttempt(from: [rec], defaultEngineID: "parakeet", includeAutomatic: false) == nil)
    }

    @Test("A transient automatic failure is retried after 1 hour, then 6, then left to a manual retry")
    func transientFailureRetriesOnABackoff() async throws {
        let rec = makeRecording(createdAtOffset: 10)
        let key = TranscriptionJobKey(recordingId: rec.id, engineId: "cohere")
        let start = Date(timeIntervalSince1970: 1_796_060_000)
        let hour: TimeInterval = 3_600

        func fail(at now: Date, kind: TranscriptionFailureRecord.Kind) async throws {
            // Each attempt runs after a relaunch, so the schedule must survive in the state file.
            let planner = try TranscriptionQueuePlanner(stateFileURL: stateURL)
            let attempt = try #require(await planner.nextAttempt(from: [rec], defaultEngineID: "cohere", now: now))
            #expect(attempt.isManualRetry == false)
            _ = try await planner.markFailed(attemptId: attempt.attemptId, kind: kind, message: "GPU error", now: now)
        }
        func next(at now: Date) async throws -> TranscriptionAttempt? {
            let planner = try TranscriptionQueuePlanner(stateFileURL: stateURL)
            let attempt = try await planner.nextAttempt(from: [rec], defaultEngineID: "cohere", now: now)
            if let attempt { _ = try await planner.releaseActiveAttempt(attemptId: attempt.attemptId) }
            return attempt
        }

        try await fail(at: start, kind: .failed)
        #expect(try await next(at: start + hour - 1) == nil)

        // The failure stays recorded (and visible) while its retry runs.
        let planner = try TranscriptionQueuePlanner(stateFileURL: stateURL)
        let retry = try #require(await planner.nextAttempt(from: [rec], defaultEngineID: "cohere", now: start + hour))
        #expect(await planner.failure(for: key)?.attemptCount == 1)
        _ = try await planner.releaseActiveAttempt(attemptId: retry.attemptId)

        try await fail(at: start + hour, kind: .engineUnavailable)
        #expect(try await next(at: start + 7 * hour - 1) == nil)
        try await fail(at: start + 7 * hour, kind: .failed)
        #expect(try await next(at: start + 1_000 * hour) == nil)

        let reopened = try TranscriptionQueuePlanner(stateFileURL: stateURL)
        #expect(await reopened.failure(for: key)?.attemptCount == 3)
        try await reopened.requestRetry(recordingId: rec.id, engineId: "cohere")
        #expect(try await reopened.nextAttempt(from: [rec], defaultEngineID: "cohere")?.isManualRetry == true)
    }

    @Test("A retry that succeeds clears the failure, and one that crashes twice stops at the crash guard")
    func retryOutcomes() async throws {
        let rec = makeRecording(createdAtOffset: 10)
        let key = TranscriptionJobKey(recordingId: rec.id, engineId: "cohere")
        let start = Date(timeIntervalSince1970: 1_796_060_000)
        let later = start + 3_600

        let planner = try TranscriptionQueuePlanner()
        let first = try #require(await planner.nextAttempt(from: [rec], defaultEngineID: "cohere", now: start))
        _ = try await planner.markFailed(attemptId: first.attemptId, kind: .failed, message: "Disk full", now: start)
        let retry = try #require(await planner.nextAttempt(from: [rec], defaultEngineID: "cohere", now: later))
        _ = try await planner.markCompleted(attemptId: retry.attemptId)
        #expect(await planner.allFailures().isEmpty)

        let failed = try TranscriptionQueuePlanner(stateFileURL: stateURL)
        let attempt = try #require(await failed.nextAttempt(from: [rec], defaultEngineID: "cohere", now: start))
        _ = try await failed.markFailed(attemptId: attempt.attemptId, kind: .failed, message: "Disk full", now: start)
        for crash in 1...2 {
            let running = try TranscriptionQueuePlanner(stateFileURL: stateURL)
            #expect(try await running.nextAttempt(from: [rec], defaultEngineID: "cohere", now: later) != nil)
            let relaunched = try TranscriptionQueuePlanner(stateFileURL: stateURL)
            _ = try await relaunched.recoverFromInterruptedLaunch(now: later)
            #expect(await relaunched.failure(for: key)?.kind == (crash == 1 ? .failed : .crashedRepeatedly))
        }
        let guarded = try TranscriptionQueuePlanner(stateFileURL: stateURL)
        #expect(try await guarded.nextAttempt(from: [rec], defaultEngineID: "cohere", now: later + 1_000_000) == nil)
    }

    @Test("A due retry runs after every new recording")
    func newRecordingsBeforeRetries() async throws {
        let planner = try TranscriptionQueuePlanner()
        let start = Date(timeIntervalSince1970: 1_796_060_000)
        let failed = makeRecording(createdAtOffset: 0)
        let newer = [makeRecording(createdAtOffset: 10), makeRecording(createdAtOffset: 20)]

        let first = try #require(await planner.nextAttempt(from: [failed], defaultEngineID: "cohere", now: start))
        _ = try await planner.markFailed(attemptId: first.attemptId, kind: .failed, message: "GPU error", now: start)

        // The failed recording is the oldest, which would otherwise put it first.
        var order: [UUID] = []
        var waiting = [failed] + newer
        while let attempt = try await planner.nextAttempt(from: waiting, defaultEngineID: "cohere", now: start + 3_600) {
            order.append(attempt.key.recordingId)
            _ = try await planner.markCompleted(attemptId: attempt.attemptId)
            waiting.removeAll { $0.id == attempt.key.recordingId }
        }
        #expect(order == newer.map(\.id) + [failed.id])
    }

    @Test("Failures a retry can't fix, and ones the user asked for, wait for a manual retry", arguments: [
        TranscriptionFailureRecord.Kind.missingLanguageModel, .unreadableAudio, .crashedRepeatedly, .failed,
    ])
    func manualOnlyFailures(kind: TranscriptionFailureRecord.Kind) async throws {
        let planner = try TranscriptionQueuePlanner()
        let rec = makeRecording(createdAtOffset: 0)
        let start = Date(timeIntervalSince1970: 1_796_060_000)
        // `.failed` would be retried had automatic work failed; here the user asked for the attempt.
        if kind == .failed { try await planner.requestRetry(recordingId: rec.id, engineId: "cohere") }
        let attempt = try #require(await planner.nextAttempt(from: [rec], defaultEngineID: "cohere", now: start))
        _ = try await planner.markFailed(attemptId: attempt.attemptId, kind: kind, message: "No", now: start)
        #expect(try await planner.nextAttempt(from: [rec], defaultEngineID: "cohere", now: start + 1_000_000) == nil)
    }

    @Test("A failure saved by an older build loads and is retried")
    func olderStateFile() async throws {
        let rec = makeRecording(createdAtOffset: 0)
        try Data("""
        {"crashCounts":[],"failures":[{"attemptCount":1,"failedAt":"2026-12-01T09:00:00.000Z","key":{"engineId":"cohere",\
        "recordingId":"\(rec.id.uuidString)"},"kind":"failed","message":"GPU error"}],"manualRetries":[]}
        """.utf8).write(to: stateURL)

        let planner = try TranscriptionQueuePlanner(stateFileURL: stateURL)
        #expect(await planner.allFailures().map(\.attemptCount) == [1])
        #expect(try await planner.nextAttempt(from: [rec], defaultEngineID: "cohere") != nil)
    }
}
