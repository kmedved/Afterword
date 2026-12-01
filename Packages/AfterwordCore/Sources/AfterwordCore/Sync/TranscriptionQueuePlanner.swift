import Foundation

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

    public init(
        key: TranscriptionJobKey,
        kind: Kind,
        message: String,
        failedAt: Date = Date(),
        attemptCount: Int = 1
    ) {
        self.key = key
        self.kind = kind
        self.message = message
        self.failedAt = failedAt
        self.attemptCount = max(1, attemptCount)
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
                let data = try Data(contentsOf: stateFileURL)
                let snapshot = try AfterwordJSONCoding.makeDecoder().decode(
                    TranscriptionQueueSnapshot.self,
                    from: data
                )
                self.inFlightAttempt = snapshot.inFlightAttempt
                self.failuresByKey = Dictionary(uniqueKeysWithValues: snapshot.failures.map { ($0.key, $0) })
                self.crashCountsByKey = Dictionary(uniqueKeysWithValues: snapshot.crashCounts.map { ($0.key, $0.count) })
                self.manualRetryQueue = snapshot.manualRetries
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
        inFlightAttempt = nil

        let updatedCount = (crashCountsByKey[interrupted.key] ?? 0) + 1
        crashCountsByKey[interrupted.key] = updatedCount

        if updatedCount >= maxCrashAttempts {
            failuresByKey[interrupted.key] = TranscriptionFailureRecord(
                key: interrupted.key,
                kind: .crashedRepeatedly,
                message: "Transcription stopped unexpectedly \(updatedCount) times. Retry manually to run again.",
                failedAt: now,
                attemptCount: updatedCount
            )
        } else if interrupted.isManualRetry {
            manualRetryQueue.removeAll { $0.key == interrupted.key }
            manualRetryQueue.insert(
                PendingManualRetry(
                    key: interrupted.key,
                    localeIdentifier: interrupted.localeIdentifier,
                    requestedAt: interrupted.startedAt
                ),
                at: 0
            )
        }

        try persistState()
        return interrupted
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
        failuresByKey.removeValue(forKey: key)
        crashCountsByKey.removeValue(forKey: key)
        manualRetryQueue.removeAll { $0.key == key }
        manualRetryQueue.append(
            PendingManualRetry(key: key, localeIdentifier: localeIdentifier, requestedAt: now)
        )
        try persistState()
    }

    /// Clears state for a trashed or deleted recording.
    /// Returns the cancelled active `attemptId` if the worker must terminate its running job.
    @discardableResult
    public func handleRecordingRemoved(recordingId: UUID) throws -> UUID? {
        failuresByKey = failuresByKey.filter { $0.key.recordingId != recordingId }
        crashCountsByKey = crashCountsByKey.filter { $0.key.recordingId != recordingId }
        manualRetryQueue.removeAll { $0.key.recordingId == recordingId }

        var cancelledAttemptId: UUID?
        if let active = inFlightAttempt, active.key.recordingId == recordingId {
            cancelledAttemptId = active.attemptId
            inFlightAttempt = nil
        }

        try persistState()
        return cancelledAttemptId
    }

    /// Marks an attempt complete ONLY if `attemptId` matches the active attempt.
    /// Returns `false` for stale completions so they cannot mutate queue state.
    @discardableResult
    public func markCompleted(attemptId: UUID) throws -> Bool {
        guard let active = inFlightAttempt, active.attemptId == attemptId else {
            return false
        }
        inFlightAttempt = nil
        failuresByKey.removeValue(forKey: active.key)
        crashCountsByKey.removeValue(forKey: active.key)
        manualRetryQueue.removeAll { $0.key == active.key }
        try persistState()
        return true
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
        inFlightAttempt = nil
        let previousAttempts = failuresByKey[active.key]?.attemptCount ?? 0
        failuresByKey[active.key] = TranscriptionFailureRecord(
            key: active.key,
            kind: kind,
            message: message,
            failedAt: now,
            attemptCount: previousAttempts + 1
        )
        try persistState()
        return true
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
        inFlightAttempt = nil
        if preserveManualRetry && active.isManualRetry {
            manualRetryQueue.removeAll { $0.key == active.key }
            manualRetryQueue.insert(
                PendingManualRetry(
                    key: active.key,
                    localeIdentifier: active.localeIdentifier,
                    requestedAt: active.startedAt
                ),
                at: 0
            )
        }
        try persistState()
        return true
    }

    /// Picks the next eligible job, persists it as `inFlightAttempt` before returning, and returns it.
    /// Manual retries take priority (and remain queued if audio is still downloading); automatic work
    /// selects the oldest live recording with local audio missing a transcript for `defaultEngineID`
    /// when `includeAutomatic` is `true`.
    public func nextAttempt(
        from recordings: [StoredRecording],
        defaultEngineID: String,
        includeAutomatic: Bool = true,
        now: Date = Date()
    ) throws -> TranscriptionAttempt? {
        guard inFlightAttempt == nil else {
            return nil
        }

        let byID = Dictionary(uniqueKeysWithValues: recordings.map { ($0.id, $0) })

        // Prune manual retries only if the recording is explicitly trashed or tombstoned.
        // Keep retries waiting if the recording simply hasn't finished downloading audio yet.
        var didMutate = false
        for index in manualRetryQueue.indices.reversed() {
            let pending = manualRetryQueue[index]
            if let rec = byID[pending.key.recordingId], !rec.manifest.isLive {
                manualRetryQueue.remove(at: index)
                didMutate = true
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
            try persistState()
            return attempt
        }

        if didMutate {
            try persistState()
        }

        guard includeAutomatic else {
            return nil
        }

        let eligible = recordings
            .filter { recording in
                let key = TranscriptionJobKey(recordingId: recording.id, engineId: defaultEngineID)
                return recording.isReadyForTranscription(engineID: defaultEngineID)
                    && failuresByKey[key] == nil
            }
            .sorted { lhs, rhs in
                if lhs.manifest.createdAt != rhs.manifest.createdAt {
                    return lhs.manifest.createdAt < rhs.manifest.createdAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }

        guard let chosen = eligible.first, let audioURL = chosen.audioURL else {
            return nil
        }

        let attempt = TranscriptionAttempt(
            key: TranscriptionJobKey(recordingId: chosen.id, engineId: defaultEngineID),
            audioURL: audioURL,
            localeIdentifier: chosen.manifest.localeIdentifier,
            startedAt: now,
            isManualRetry: false
        )
        inFlightAttempt = attempt
        try persistState()
        return attempt
    }

    private func persistState() throws {
        guard let stateFileURL else { return }
        let data = try AfterwordJSONCoding.makeEncoder().encode(snapshot())
        try data.write(to: stateFileURL, options: [.atomic])
    }
}
