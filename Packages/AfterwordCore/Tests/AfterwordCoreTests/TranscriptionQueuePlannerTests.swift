import Foundation
import Testing
@testable import AfterwordCore

@Suite("Persisted Mac Transcription Queue Planner")
struct TranscriptionQueuePlannerTests {
    private func makeTempStateURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AfterwordQueueTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("queue-state.json")
    }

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
        let stateURL = try makeTempStateURL()
        defer { try? FileManager.default.removeItem(at: stateURL.deletingLastPathComponent()) }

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
        let stateURL = try makeTempStateURL()
        defer { try? FileManager.default.removeItem(at: stateURL.deletingLastPathComponent()) }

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

    @Test("Manual retry requested while audio is still downloading waits instead of being dropped")
    func manualRetryWaitsForAudioDownload() async throws {
        let stateURL = try makeTempStateURL()
        defer { try? FileManager.default.removeItem(at: stateURL.deletingLastPathComponent()) }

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
        let stateURL = try makeTempStateURL()
        defer { try? FileManager.default.removeItem(at: stateURL.deletingLastPathComponent()) }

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
        let stateURL = try makeTempStateURL()
        defer { try? FileManager.default.removeItem(at: stateURL.deletingLastPathComponent()) }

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
}
