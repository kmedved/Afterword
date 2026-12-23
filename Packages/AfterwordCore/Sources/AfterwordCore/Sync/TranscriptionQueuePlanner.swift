import Foundation

/// Whether the hub's import backfill lane may transcribe bulk-imported recordings. Off unless the user enables it
/// on the hub; `paused` (e.g. during benchmark speed runs) stops it without forgetting the choice.
public struct ImportBackfillPolicy: Sendable, Equatable, Codable {
    public var enabled: Bool
    public var paused: Bool

    public init(enabled: Bool, paused: Bool = false) {
        self.enabled = enabled
        self.paused = paused
    }

    public static let disabled = ImportBackfillPolicy(enabled: false)

    /// `touch <library>/Imports/backfill.pause` pauses the backfill from scripts (e.g. bench speed runs) without
    /// touching app settings; remove it to resume.
    public static func pauseFlagURL(libraryRoot: URL) -> URL {
        libraryRoot.appendingPathComponent("Imports", isDirectory: true).appendingPathComponent("backfill.pause")
    }

    public static func isPausedByFlag(libraryRoot: URL) -> Bool {
        FileManager.default.fileExists(atPath: pauseFlagURL(libraryRoot: libraryRoot).path)
    }

    public var isRunning: Bool {
        enabled && !paused
    }
}

public struct TranscriptionJobKey: Codable, Sendable, Equatable, Hashable {
    public let recordingId: UUID
    public let engineId: String

    public init(recordingId: UUID, engineId: String) {
        self.recordingId = recordingId
        self.engineId = engineId
    }
}

public struct TranscriptionAttempt: Codable, Sendable, Equatable, Hashable {
    public let attemptId: UUID
    public let key: TranscriptionJobKey
    public let audioURL: URL
    public let localeIdentifier: String?
    public let startedAt: Date
    public let isManualRetry: Bool

    public init(
        attemptId: UUID = UUID(),
        key: TranscriptionJobKey,
        audioURL: URL,
        localeIdentifier: String? = nil,
        startedAt: Date = Date(),
        isManualRetry: Bool = false
    ) {
        self.attemptId = attemptId
        self.key = key
        self.audioURL = audioURL
        self.localeIdentifier = localeIdentifier
        self.startedAt = startedAt
        self.isManualRetry = isManualRetry
    }
}

public struct PendingManualRetry: Codable, Sendable, Equatable, Hashable {
    public let key: TranscriptionJobKey
    public let localeIdentifier: String?
    public let requestedAt: Date

    public init(
        key: TranscriptionJobKey,
        localeIdentifier: String? = nil,
        requestedAt: Date = Date()
    ) {
        self.key = key
        self.localeIdentifier = localeIdentifier
        self.requestedAt = requestedAt
    }
}

public struct TranscriptionFailureRecord: Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case missingLanguageModel
        case unreadableAudio
        case engineUnavailable
        case crashedRepeatedly
        case failed
    }

    public let key: TranscriptionJobKey
    public let kind: Kind
    public let message: String
    public let failedAt: Date
    public let attemptCount: Int
    /// The language explicitly requested for the failed manual attempt, so Retry can reuse it.
    public let localeIdentifier: String?
    /// The user asked for the failed attempt; automatic work never repeats those. Nil in files from older builds.
    public let wasManual: Bool?

    public init(
        key: TranscriptionJobKey,
        kind: Kind,
        message: String,
        failedAt: Date = Date(),
        attemptCount: Int = 1,
        localeIdentifier: String? = nil,
        wasManual: Bool? = nil
    ) {
        self.key = key
        self.kind = kind
        self.message = message
        self.failedAt = failedAt
        self.attemptCount = max(1, attemptCount)
        self.localeIdentifier = localeIdentifier
        self.wasManual = wasManual
    }

    /// Waits before the second and third automatic attempt. After the third, only a manual retry runs it again.
    static let automaticRetryDelays: [TimeInterval] = [3_600, 6 * 3_600]

    /// When automatic work may try this job again; nil when only a manual retry can.
    public var nextAutomaticRetryAt: Date? {
        guard kind == .failed || kind == .engineUnavailable,
              wasManual != true, localeIdentifier == nil,
              Self.automaticRetryDelays.indices.contains(attemptCount - 1) else { return nil }
        return failedAt.addingTimeInterval(Self.automaticRetryDelays[attemptCount - 1])
    }
}

public struct TranscriptionQueueSnapshot: Codable, Sendable, Equatable {
    public var inFlightAttempt: TranscriptionAttempt?
    public var failures: [TranscriptionFailureRecord]
    public var crashCounts: [CrashCountEntry]
    public var manualRetries: [PendingManualRetry]

    public struct CrashCountEntry: Codable, Sendable, Equatable {
        public let key: TranscriptionJobKey
        public let count: Int

        public init(key: TranscriptionJobKey, count: Int) {
            self.key = key
            self.count = count
        }
    }

    public init(
        inFlightAttempt: TranscriptionAttempt? = nil,
        failures: [TranscriptionFailureRecord] = [],
        crashCounts: [CrashCountEntry] = [],
        manualRetries: [PendingManualRetry] = []
    ) {
        self.inFlightAttempt = inFlightAttempt
        self.failures = failures
        self.crashCounts = crashCounts
        self.manualRetries = manualRetries
    }
}

/// Persisted serial queue planner for Mac transcription.
/// - Keyed by `(recordingId, engineId)` so multiple engines can transcribe the same recording cleanly.
/// - Fences completions by `attemptId` so stale results after delete or newer retry are discarded.
/// - Persists the active attempt before launch and guards against repeated crashes on the same job.
public actor TranscriptionQueuePlanner {
    public let stateFileURL: URL?
    public let maxCrashAttempts: Int

    private var inFlightAttempt: TranscriptionAttempt?
    private var failuresByKey: [TranscriptionJobKey: TranscriptionFailureRecord] = [:]
    private var crashCountsByKey: [TranscriptionJobKey: Int] = [:]
    private var manualRetryQueue: [PendingManualRetry] = []

    public init(
        stateFileURL: URL? = nil,
        maxCrashAttempts: Int = 2
    ) throws {
        self.stateFileURL = stateFileURL
        self.maxCrashAttempts = max(1, maxCrashAttempts)

        if let stateFileURL {
            let parent = stateFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: stateFileURL.path) {
                do {
                    let data = try Data(contentsOf: stateFileURL)
                    let snapshot = try AfterwordJSONCoding.makeDecoder().decode(
                        TranscriptionQueueSnapshot.self,
                        from: data
                    )
                    self.inFlightAttempt = snapshot.inFlightAttempt
                    self.failuresByKey = Dictionary(snapshot.failures.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
                    self.crashCountsByKey = Dictionary(snapshot.crashCounts.map { ($0.key, $0.count) }, uniquingKeysWith: { _, last in last })
                    self.manualRetryQueue = snapshot.manualRetries
                } catch {
                    // A corrupt queue file must never disable transcription entirely: keep it aside and
                    // start with an empty queue (automatic work is rediscovered from the library).
                    CorruptStateBackup.backUp(stateFileURL)
                }
            }
        }
    }

    public func activeAttempt() -> TranscriptionAttempt? {
        inFlightAttempt
    }

    public func failure(for key: TranscriptionJobKey) -> TranscriptionFailureRecord? {
        failuresByKey[key]
    }

    public func allFailures() -> [TranscriptionFailureRecord] {
        failuresByKey.values.sorted {
            if $0.key.recordingId != $1.key.recordingId {
                return $0.key.recordingId.uuidString < $1.key.recordingId.uuidString
            }
            return $0.key.engineId < $1.key.engineId
        }
    }

    public func pendingManualRetries() -> [PendingManualRetry] {
        manualRetryQueue
    }

    public func snapshot() -> TranscriptionQueueSnapshot {
        TranscriptionQueueSnapshot(
            inFlightAttempt: inFlightAttempt,
            failures: allFailures(),
            crashCounts: crashCountsByKey.map {
                TranscriptionQueueSnapshot.CrashCountEntry(key: $0.key, count: $0.value)
            }.sorted {
                if $0.key.recordingId != $1.key.recordingId {
                    return $0.key.recordingId.uuidString < $1.key.recordingId.uuidString
                }
                return $0.key.engineId < $1.key.engineId
            },
            manualRetries: pendingManualRetries()
        )
    }

    public func crashCount(for key: TranscriptionJobKey) -> Int {
        crashCountsByKey[key] ?? 0
    }

    /// Call on app launch before starting the worker. If a previous run left an `inFlightAttempt`
    /// on disk, records an interrupted crash attempt; once `maxCrashAttempts` is reached, marks
    /// the job failed until an explicit manual retry to prevent crash loops.
    @discardableResult
    public func recoverFromInterruptedLaunch(now: Date = Date()) throws -> TranscriptionAttempt? {
        guard let interrupted = inFlightAttempt else {
            return nil
        }
        return try transact {
            inFlightAttempt = nil

            let updatedCount = (crashCountsByKey[interrupted.key] ?? 0) + 1
            crashCountsByKey[interrupted.key] = updatedCount

            if updatedCount >= maxCrashAttempts {
                failuresByKey[interrupted.key] = TranscriptionFailureRecord(
                    key: interrupted.key,
                    kind: .crashedRepeatedly,
                    message: "Transcription stopped unexpectedly \(updatedCount) times. Retry manually to run again.",
                    failedAt: now,
                    attemptCount: updatedCount,
                    localeIdentifier: interrupted.isManualRetry ? interrupted.localeIdentifier : nil
                )
            } else if interrupted.isManualRetry {
                requeueAtFront(interrupted)
            }
            return interrupted
        }
    }

    /// Puts a released or interrupted manual attempt back at the front of the queue, unless the same job is
    /// already queued. The attempt's own entry left the queue when it started, so any entry present now is a
    /// newer request (e.g. another language) and wins, even if both share a timestamp.
    private func requeueAtFront(_ attempt: TranscriptionAttempt) {
        guard !manualRetryQueue.contains(where: { $0.key == attempt.key }) else { return }
        manualRetryQueue.insert(
            PendingManualRetry(
                key: attempt.key,
                localeIdentifier: attempt.localeIdentifier,
                requestedAt: attempt.startedAt
            ),
            at: 0
        )
    }

    /// Applies a mutation and persists it; if the write fails, memory is restored to what's on disk, so the
    /// in-memory queue never runs ahead of (or disagrees with) the persisted one.
    private func transact<T>(_ body: () throws -> T) throws -> T {
        let saved = (inFlightAttempt, failuresByKey, crashCountsByKey, manualRetryQueue)
        do {
            let result = try body()
            let changed = saved.0 != inFlightAttempt
                || saved.1 != failuresByKey
                || saved.2 != crashCountsByKey
                || saved.3 != manualRetryQueue
            if changed {
                try persistState()
            }
            return result
        } catch {
            (inFlightAttempt, failuresByKey, crashCountsByKey, manualRetryQueue) = saved
            throw error
        }
    }

    /// Requests a manual retry (or re-transcription with another engine or locale).
    /// Persisted and retained even if the recording's audio is still downloading.
    public func requestRetry(
        recordingId: UUID,
        engineId: String,
        localeIdentifier: String? = nil,
        now: Date = Date()
    ) throws {
        let key = TranscriptionJobKey(recordingId: recordingId, engineId: engineId)
        try transact {
            failuresByKey.removeValue(forKey: key)
            crashCountsByKey.removeValue(forKey: key)
            manualRetryQueue.removeAll { $0.key == key }
            manualRetryQueue.append(
                PendingManualRetry(key: key, localeIdentifier: localeIdentifier, requestedAt: now)
            )
        }
    }

    /// Clears state for a trashed or deleted recording.
    /// Returns the cancelled active `attemptId` if the worker must terminate its running job.
    @discardableResult
    public func handleRecordingRemoved(recordingId: UUID) throws -> UUID? {
        try transact {
            failuresByKey = failuresByKey.filter { $0.key.recordingId != recordingId }
            crashCountsByKey = crashCountsByKey.filter { $0.key.recordingId != recordingId }
            manualRetryQueue.removeAll { $0.key.recordingId == recordingId }

            var cancelledAttemptId: UUID?
            if let active = inFlightAttempt, active.key.recordingId == recordingId {
                cancelledAttemptId = active.attemptId
                inFlightAttempt = nil
            }
            return cancelledAttemptId
        }
    }

    /// Marks an attempt complete ONLY if `attemptId` matches the active attempt.
    /// Returns `false` for stale completions so they cannot mutate queue state.
    @discardableResult
    public func markCompleted(attemptId: UUID) throws -> Bool {
        guard let active = inFlightAttempt, active.attemptId == attemptId else {
            return false
        }
        return try transact {
            inFlightAttempt = nil
            failuresByKey.removeValue(forKey: active.key)
            crashCountsByKey.removeValue(forKey: active.key)
            // Keep a retry the user requested after this attempt started (e.g. a different language).
            manualRetryQueue.removeAll { $0.key == active.key && $0.requestedAt <= active.startedAt }
            return true
        }
    }

    /// Marks an attempt failed ONLY if `attemptId` matches the active attempt.
    @discardableResult
    public func markFailed(
        attemptId: UUID,
        kind: TranscriptionFailureRecord.Kind,
        message: String,
        now: Date = Date()
    ) throws -> Bool {
        guard let active = inFlightAttempt, active.attemptId == attemptId else {
            return false
        }
        return try transact {
            inFlightAttempt = nil
            let previousAttempts = failuresByKey[active.key]?.attemptCount ?? 0
            failuresByKey[active.key] = TranscriptionFailureRecord(
                key: active.key,
                kind: kind,
                message: message,
                failedAt: now,
                attemptCount: previousAttempts + 1,
                localeIdentifier: active.isManualRetry ? active.localeIdentifier : nil,
                wasManual: active.isManualRetry
            )
            return true
        }
    }

    /// Drops queued retries, failures, and crash counts for recordings that are no longer live (trashed or
    /// deleted, including remotely), and releases the in-flight attempt if its recording is gone.
    /// Returns the cancelled in-flight `attemptId`, if any.
    @discardableResult
    public func reconcileRemovedRecordings(liveIDs: Set<UUID>) throws -> UUID? {
        try transact {
            manualRetryQueue.removeAll { !liveIDs.contains($0.key.recordingId) }
            failuresByKey = failuresByKey.filter { liveIDs.contains($0.key.recordingId) }
            crashCountsByKey = crashCountsByKey.filter { liveIDs.contains($0.key.recordingId) }
            var cancelledAttemptId: UUID?
            if let active = inFlightAttempt, !liveIDs.contains(active.key.recordingId) {
                cancelledAttemptId = active.attemptId
                inFlightAttempt = nil
            }
            return cancelledAttemptId
        }
    }

    /// Releases any active in-flight attempt during a graceful app termination or explicit cancellation
    /// without penalizing the job's crash counter.
    public func releaseActiveAttemptForGracefulShutdown() throws {
        guard let active = inFlightAttempt else { return }
        _ = try releaseActiveAttempt(attemptId: active.attemptId, preserveManualRetry: true)
    }

    /// Releases the active attempt ONLY if `attemptId` matches, without penalizing its crash counter.
    /// When `preserveManualRetry` is true and the attempt was user-initiated, re-queues it at the front.
    @discardableResult
    public func releaseActiveAttempt(attemptId: UUID, preserveManualRetry: Bool = true) throws -> Bool {
        guard let active = inFlightAttempt, active.attemptId == attemptId else {
            return false
        }
        return try transact {
            inFlightAttempt = nil
            if preserveManualRetry && active.isManualRetry {
                requeueAtFront(active)
            }
            return true
        }
    }

    /// Picks the next eligible job, persists it as `inFlightAttempt` before returning, and returns it.
    /// Manual retries take priority (and remain queued if audio is still downloading); automatic work
    /// selects the oldest live recording with local audio missing a transcript for `defaultEngineID`
    /// when `includeAutomatic` is `true`.
    ///
    /// `preferredModel` (the model the default engine would use now) lets automatic work upgrade a transcript
    /// made by a lower-quality model of the same engine.
    ///
    /// The new in-flight attempt is persisted before it is published; if the write fails nothing changes in
    /// memory either, so a transient disk error can't leave a phantom in-flight attempt that blocks the queue.
    ///
    /// Bulk-imported recordings (`manifest.isBulkImport`) never enter the automatic lane. They are only picked by
    /// the import backfill lane, which runs when `importBackfill` is enabled (an explicit hub setting), takes the
    /// newest import first, and always yields to new recordings: it is consulted only when no manual retry and no
    /// automatic job is eligible.
    ///
    /// A recording whose automatic attempt failed for a reason that can pass (`nextAutomaticRetryAt`) is tried again
    /// once its wait is over, after every recording that hasn't failed. Its failure stays recorded until one succeeds.
    public func nextAttempt(
        from recordings: [StoredRecording],
        defaultEngineID: String,
        includeAutomatic: Bool = true,
        preferredModel: String? = nil,
        importBackfill: ImportBackfillPolicy = .disabled,
        now: Date = Date()
    ) throws -> TranscriptionAttempt? {
        guard inFlightAttempt == nil else {
            return nil
        }
        return try transact {
            planNextAttempt(
                from: recordings,
                defaultEngineID: defaultEngineID,
                includeAutomatic: includeAutomatic,
                preferredModel: preferredModel,
                importBackfill: importBackfill,
                now: now
            )
        }
    }

    private func planNextAttempt(
        from recordings: [StoredRecording],
        defaultEngineID: String,
        includeAutomatic: Bool,
        preferredModel: String?,
        importBackfill: ImportBackfillPolicy,
        now: Date
    ) -> TranscriptionAttempt? {

        let byID = Dictionary(uniqueKeysWithValues: recordings.map { ($0.id, $0) })

        // Prune manual retries only if the recording is explicitly trashed or tombstoned.
        // Keep retries waiting if the recording simply hasn't finished downloading audio yet.
        for index in manualRetryQueue.indices.reversed() {
            let pending = manualRetryQueue[index]
            if let rec = byID[pending.key.recordingId], !rec.manifest.isLive {
                manualRetryQueue.remove(at: index)
            }
        }

        if let readyIndex = manualRetryQueue.firstIndex(where: { pending in
            guard let rec = byID[pending.key.recordingId],
                  rec.manifest.isLive,
                  rec.audioURL != nil else {
                return false
            }
            return true
        }) {
            let pending = manualRetryQueue.remove(at: readyIndex)
            let recording = byID[pending.key.recordingId]!
            let attempt = TranscriptionAttempt(
                key: pending.key,
                audioURL: recording.audioURL!,
                localeIdentifier: pending.localeIdentifier,
                startedAt: now,
                isManualRetry: true
            )
            inFlightAttempt = attempt
            return attempt
        }

        guard includeAutomatic else {
            return nil
        }

        func failure(_ recording: StoredRecording) -> TranscriptionFailureRecord? {
            failuresByKey[TranscriptionJobKey(recordingId: recording.id, engineId: defaultEngineID)]
        }
        let eligible = recordings
            .filter { recording in
                guard recording.isReadyForTranscription(engineID: defaultEngineID, preferredModel: preferredModel) else {
                    return false
                }
                guard let failure = failure(recording) else { return true }
                return failure.nextAutomaticRetryAt.map { $0 <= now } ?? false
            }
        let (imports, native) = eligible.reduce(into: ([StoredRecording](), [StoredRecording]())) { acc, rec in
            if rec.manifest.isBulkImport { acc.0.append(rec) } else { acc.1.append(rec) }
        }
        let nativeOldestFirst = native.sorted { lhs, rhs in
            if lhs.manifest.createdAt != rhs.manifest.createdAt {
                return lhs.manifest.createdAt < rhs.manifest.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        // New recordings always come first; imported history only fills idle time, newest first.
        let backfillNewestFirst = importBackfill.isRunning
            ? imports.sorted { lhs, rhs in
                if lhs.manifest.createdAt != rhs.manifest.createdAt {
                    return lhs.manifest.createdAt > rhs.manifest.createdAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            : []

        // In each lane, recordings that haven't failed come before retries that are due.
        guard let chosen = nativeOldestFirst.first(where: { failure($0) == nil }) ?? nativeOldestFirst.first
                ?? backfillNewestFirst.first(where: { failure($0) == nil }) ?? backfillNewestFirst.first,
              let audioURL = chosen.audioURL else {
            return nil
        }

        // Automatic work carries no explicit language: the Default language setting (or engine auto-detection)
        // decides, not whichever locale the recording device happened to use.
        let attempt = TranscriptionAttempt(
            key: TranscriptionJobKey(recordingId: chosen.id, engineId: defaultEngineID),
            audioURL: audioURL,
            localeIdentifier: nil,
            startedAt: now,
            isManualRetry: false
        )
        inFlightAttempt = attempt
        return attempt
    }

    private func persistState() throws {
        guard let stateFileURL else { return }
        let data = try AfterwordJSONCoding.makeEncoder().encode(snapshot())
        try data.write(to: stateFileURL, options: [.atomic])
    }
}
