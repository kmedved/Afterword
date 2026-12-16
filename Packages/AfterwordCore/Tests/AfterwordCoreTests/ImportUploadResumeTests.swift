import Foundation
import Testing
@testable import AfterwordCore

/// CBT-40: an approved import upload the pacer holds must resume by itself once the pacer allows it, without an
/// external `Imports/library-changed` poke (CBT-39 saw paced uploads stop after the first file).
@Suite("Import upload pacing resumes by itself")
struct ImportUploadResumeTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("nextAllowedDate waits out the minimum interval")
    func minimumInterval() {
        var pacer = ImportUploadPacer(minimumInterval: 60, maxBytesPerHour: 1_000_000)
        pacer.record(bytes: 100, now: t0)
        let now = t0.addingTimeInterval(10)
        let next = pacer.nextAllowedDate(bytes: 100, now: now)
        #expect(next == t0.addingTimeInterval(60))
        #expect(pacer.canUpload(bytes: 100, now: next))
        #expect(!pacer.canUpload(bytes: 100, now: next.addingTimeInterval(-0.001)))
        #expect(pacer.nextAllowedDate(bytes: 100, now: next) == next)
    }

    @Test("nextAllowedDate waits for the oldest uploads to leave the rolling hour")
    func hourlyBudget() {
        var pacer = ImportUploadPacer(minimumInterval: 60, maxBytesPerHour: 3_000)
        pacer.record(bytes: 2_000, now: t0)
        pacer.record(bytes: 900, now: t0.addingTimeInterval(100))
        let now = t0.addingTimeInterval(200)
        let next = pacer.nextAllowedDate(bytes: 1_000, now: now)
        #expect(next == t0.addingTimeInterval(3_600))
        #expect(pacer.canUpload(bytes: 1_000, now: next))
        #expect(!pacer.canUpload(bytes: 1_000, now: next.addingTimeInterval(-0.001)))
    }

    @Test("nextAllowedDate is the first allowed moment across varied histories")
    func firstAllowedMoment() {
        var generator = SeededGenerator(seed: 40)
        for _ in 0..<300 {
            var pacer = ImportUploadPacer(minimumInterval: 60, maxBytesPerHour: 10_000)
            var at = t0
            for _ in 0..<Int.random(in: 0...8, using: &generator) {
                at = at.addingTimeInterval(Double.random(in: 1...900, using: &generator))
                pacer.record(bytes: Int64.random(in: 1...6_000, using: &generator), now: at)
            }
            let now = at.addingTimeInterval(Double.random(in: 0...120, using: &generator))
            let bytes = Int64.random(in: 1...12_000, using: &generator)
            let next = pacer.nextAllowedDate(bytes: bytes, now: now)
            #expect(next >= now)
            #expect(pacer.canUpload(bytes: bytes, now: next))
            if next > now {
                #expect(!pacer.canUpload(bytes: bytes, now: next.addingTimeInterval(-0.01)))
            }
        }
    }

    @Test("pacedResumeDate honors an approvals pause and is nil for records that are never paced")
    func resumeDate() {
        var pacer = ImportUploadPacer(minimumInterval: 60, maxBytesPerHour: 1_000_000)
        pacer.record(bytes: 100, now: t0)
        let paused = ImportUploadApprovals(approvedBatches: ["b": t0], pausedUntil: t0.addingTimeInterval(600))
        let open = ImportUploadApprovals(approvedBatches: ["b": t0])
        let now = t0.addingTimeInterval(5)
        #expect(ImportUploadGate.pacedResumeDate(kind: .audio(bytes: 100), approvals: open, pacer: pacer, now: now)
            == t0.addingTimeInterval(60))
        #expect(ImportUploadGate.pacedResumeDate(kind: .audio(bytes: 100), approvals: paused, pacer: pacer, now: now)
            == t0.addingTimeInterval(600))
        #expect(ImportUploadGate.pacedResumeDate(kind: .recording, approvals: open, pacer: pacer, now: now) == nil)
        #expect(ImportUploadGate.pacedResumeDate(kind: .transcript(nil), approvals: open, pacer: pacer, now: now) == nil)

        var resume = ImportPacedResume()
        resume.note(nil)
        #expect(resume.earliest == nil)
        resume.note(t0.addingTimeInterval(90))
        resume.note(t0.addingTimeInterval(60))
        resume.note(t0.addingTimeInterval(120))
        #expect(resume.earliest == t0.addingTimeInterval(60))
    }

    @Test("the timer keeps one wake-up for the earliest time and fires once")
    func timerCoalesces() async throws {
        let clock = FakeClock(now: t0)
        let fired = Counter()
        let timer = ImportUploadResumeTimer(sleep: clock.sleeper()) { await fired.increment() }
        await timer.schedule(at: t0.addingTimeInterval(90), now: t0)
        await timer.schedule(at: t0.addingTimeInterval(120), now: t0)   // later: never delays the pending wake
        #expect(await timer.pendingDate == t0.addingTimeInterval(90))
        await timer.schedule(at: t0.addingTimeInterval(60), now: t0)    // earlier: replaces it
        #expect(await timer.pendingDate == t0.addingTimeInterval(60))
        try await clock.release(maxSleepers: 2)
        try await waitUntil { await fired.value == 1 }
        #expect(await timer.pendingDate == nil)
        #expect(await timer.firedCount == 1)
        #expect(await clock.requestedDelays.contains(60))
    }

    @Test("a cancelled timer never fires, and a past date still waits the minimum delay")
    func timerCancelAndFloor() async throws {
        let clock = FakeClock(now: t0)
        let fired = Counter()
        let timer = ImportUploadResumeTimer(minimumDelay: 1, sleep: clock.sleeper()) { await fired.increment() }
        await timer.schedule(at: t0.addingTimeInterval(30), now: t0)
        await timer.cancel()
        try await clock.release(maxSleepers: 1)
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(await fired.value == 0)

        await timer.schedule(at: t0.addingTimeInterval(-500), now: t0)
        try await clock.release(maxSleepers: 1)
        try await waitUntil { await fired.value == 1 }
        #expect(await clock.requestedDelays.last == 1)
    }

    /// The CBT-39 shape: an approved batch of held audio, one upload allowed per pacer window. Every pass decides
    /// with the real gate and schedules the real timer for the earliest paced hold; the fake clock only moves when
    /// the timer sleeps. All uploads go out with no external trigger, at least `minimumInterval` apart.
    @Test("held paced uploads drain on their own, one per pacer window")
    func drainsWithoutExternalPoke() async throws {
        let clock = FakeClock(now: t0)
        let simulator = PacedUploadSimulator(
            clock: clock,
            approvals: ImportUploadApprovals(approvedBatches: ["batch": t0]),
            files: (0..<5).map { _ in Int64(30_000_000) }
        )
        let timer = ImportUploadResumeTimer(sleep: clock.autoAdvancingSleeper()) {
            await simulator.syncPass()
        }
        await simulator.attach(timer)
        await simulator.syncPass()   // the one pass `approve-upload` triggers
        try await waitUntil(timeout: 5) { await simulator.uploadedCount == 5 }

        let times = await simulator.uploadTimes
        #expect(times.count == 5)
        for (earlier, later) in zip(times, times.dropFirst()) {
            #expect(later.timeIntervalSince(earlier) >= 60)
        }
        #expect(await timer.firedCount == 4)
        #expect(await timer.pendingDate == nil)
    }

    /// CBT-50: `CKSyncEngineDelegate` sets a private `@TaskLocal` re-entrancy marker while running callbacks such as
    /// `nextRecordZoneChangeBatch`. Scheduling the resume timer from inside such a callback must not leak that
    /// task-local state into the timer's wake-up action (otherwise `CKSyncEngine.sendChanges()` traps on wake).
    @Test("timer callback does not inherit caller task-local state")
    func timerDetachesFromCallerTaskLocals() async throws {
        let clock = FakeClock(now: t0)
        let observed = BoolRecorder()
        let timer = ImportUploadResumeTimer(sleep: clock.autoAdvancingSleeper()) {
            await observed.record(DelegateContextProbe.inDelegateCallback)
        }
        await DelegateContextProbe.$inDelegateCallback.withValue(true) {
            await timer.schedule(at: t0.addingTimeInterval(60), now: t0)
        }
        try await waitUntil { await observed.count == 1 }
        #expect(await observed.values == [false])
    }
}

// MARK: - Test doubles

private actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private enum DelegateContextProbe {
    @TaskLocal static var inDelegateCallback = false
}

private actor BoolRecorder {
    private(set) var values: [Bool] = []
    var count: Int { values.count }
    func record(_ value: Bool) { values.append(value) }
}

/// A clock whose time moves only when a sleeper is released or auto-advances.
private actor FakeClock {
    private(set) var now: Date
    private(set) var requestedDelays: [TimeInterval] = []
    private var waiting: [CheckedContinuation<Void, Error>] = []

    init(now: Date) { self.now = now }

    nonisolated func sleeper() -> ImportUploadResumeTimer.Sleep {
        { [self] seconds in try await self.park(seconds) }
    }

    nonisolated func autoAdvancingSleeper() -> ImportUploadResumeTimer.Sleep {
        { [self] seconds in
            try Task.checkCancellation()
            await self.advance(by: seconds)
            try Task.checkCancellation()
        }
    }

    private func park(_ seconds: TimeInterval) async throws {
        requestedDelays.append(seconds)
        try await withCheckedThrowingContinuation { waiting.append($0) }
    }

    private func advance(by seconds: TimeInterval) {
        requestedDelays.append(seconds)
        now = now.addingTimeInterval(seconds)
    }

    /// Resumes up to `maxSleepers` parked sleepers (waiting briefly for them to park).
    func release(maxSleepers: Int) async throws {
        for _ in 0..<50 where waiting.count < maxSleepers {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let released = waiting
        waiting.removeAll()
        released.forEach { $0.resume() }
    }
}

/// Models what `AfterwordCloudSync.nextRecordZoneChangeBatch` does for approved imported audio.
private actor PacedUploadSimulator {
    private let clock: FakeClock
    private let approvals: ImportUploadApprovals
    private var pendingBytes: [Int64]
    private var pacer = ImportUploadPacer()
    private var timer: ImportUploadResumeTimer?
    private(set) var uploadTimes: [Date] = []

    init(clock: FakeClock, approvals: ImportUploadApprovals, files: [Int64]) {
        self.clock = clock
        self.approvals = approvals
        self.pendingBytes = files
    }

    var uploadedCount: Int { uploadTimes.count }

    func attach(_ timer: ImportUploadResumeTimer) { self.timer = timer }

    func syncPass() async {
        let now = await clock.now
        let manifest = RecordingManifest(
            id: UUID(), createdAt: now, sourceDevice: .mac, audioFilename: "audio.m4a", durationMs: 1_000,
            audioByteCount: 1, audioSHA256: String(repeating: "a", count: 64),
            origin: RecordingOrigin(app: .justPressRecord, importBatchID: "batch", importedAt: now)
        )
        var resume = ImportPacedResume()
        var remaining: [Int64] = []
        for bytes in pendingBytes {
            switch ImportUploadGate.decide(manifest: manifest, kind: .audio(bytes: bytes), approvals: approvals,
                                           pacer: pacer, now: now) {
            case .allow:
                pacer.record(bytes: bytes, now: now)
                uploadTimes.append(now)
            case .holdPaced:
                resume.note(ImportUploadGate.pacedResumeDate(kind: .audio(bytes: bytes), approvals: approvals,
                                                             pacer: pacer, now: now))
                remaining.append(bytes)
            case .holdUnapproved:
                remaining.append(bytes)
            }
        }
        pendingBytes = remaining
        if let date = resume.earliest, let timer {
            await timer.schedule(at: date, now: now)
        }
    }
}

private func waitUntil(timeout: TimeInterval = 2, _ condition: @Sendable () async -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    #expect(await condition(), "condition not met within \(timeout) s")
}

private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
