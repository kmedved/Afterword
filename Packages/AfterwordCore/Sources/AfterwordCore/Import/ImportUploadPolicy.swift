import Foundation

/// Hub-local record of which import batches may go to iCloud. Imported recordings, their audio, and imported
/// transcripts stay on the hub until their batch is approved here (`afterword-import approve-upload <batch>`), so a
/// commit — or a pilot run — never uploads anything by itself.
public struct ImportUploadApprovals: Codable, Sendable, Equatable {
    public var approvedBatches: [String: Date]
    /// While set, approved imported audio is still held (e.g. after iCloud reported it is full).
    public var pausedUntil: Date?

    public init(approvedBatches: [String: Date] = [:], pausedUntil: Date? = nil) {
        self.approvedBatches = approvedBatches
        self.pausedUntil = pausedUntil
    }

    public static func url(libraryRoot: URL) -> URL {
        libraryRoot.appendingPathComponent("Imports", isDirectory: true).appendingPathComponent("upload-approvals.json")
    }

    /// Missing or unreadable means nothing is approved (fail closed).
    public static func load(libraryRoot: URL) -> ImportUploadApprovals {
        guard let data = try? Data(contentsOf: url(libraryRoot: libraryRoot)),
              let decoded = try? AfterwordJSONCoding.makeDecoder().decode(ImportUploadApprovals.self, from: data) else {
            return ImportUploadApprovals()
        }
        return decoded
    }

    public func save(libraryRoot: URL) throws {
        let target = Self.url(libraryRoot: libraryRoot)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try AfterwordJSONCoding.makeEncoder().encode(self).write(to: target, options: .atomic)
    }

    public func isApproved(_ batchID: String?) -> Bool {
        guard let batchID else { return true }
        return approvedBatches[batchID] != nil
    }
}

/// Spreads imported audio uploads out so a history import never floods iCloud or the uplink: at most one imported
/// `AudioFile` per `minimumInterval` and at most `maxBytesPerHour` in any rolling hour. New recordings are never
/// paced.
public struct ImportUploadPacer: Codable, Sendable, Equatable {
    public var minimumInterval: TimeInterval
    public var maxBytesPerHour: Int64
    public private(set) var history: [Upload]

    public struct Upload: Codable, Sendable, Equatable {
        public let at: Date
        public let bytes: Int64
    }

    public init(minimumInterval: TimeInterval = 60, maxBytesPerHour: Int64 = 1_500_000_000, history: [Upload] = []) {
        self.minimumInterval = minimumInterval
        self.maxBytesPerHour = maxBytesPerHour
        self.history = history
    }

    public func canUpload(bytes: Int64, now: Date) -> Bool {
        let recent = history.filter { now.timeIntervalSince($0.at) < 3_600 }
        if let last = recent.map(\.at).max(), now.timeIntervalSince(last) < minimumInterval { return false }
        let used = recent.reduce(Int64(0)) { $0 + $1.bytes }
        // A single file larger than the hourly budget may still go when nothing else went this hour.
        return used == 0 || used + bytes <= maxBytesPerHour
    }

    public mutating func record(bytes: Int64, now: Date) {
        history = history.filter { now.timeIntervalSince($0.at) < 3_600 } + [Upload(at: now, bytes: bytes)]
    }
}

/// The single decision CloudKit sync asks before sending any record that belongs to an import.
public enum ImportUploadGate {
    public enum RecordKind: Sendable, Equatable {
        case recording
        case audio(bytes: Int64)
        case transcript(TranscriptProvenance?)
    }

    public enum Decision: Sendable, Equatable {
        case allow
        /// The import batch isn't approved for upload yet.
        case holdUnapproved
        /// Approved, but the pacer (or a quota pause) says not yet.
        case holdPaced
    }

    /// - `recordInCloud`: CloudKit already has this exact record (cached server record), e.g. an imported recording
    ///   another device approved and uploaded. Edits to it (rename, tags, speaker names) always flow, so only the hub
    ///   that holds the approvals file ever gates anything.
    /// - `parentInCloud`: CloudKit already has the recording this record belongs to.
    public static func decide(
        manifest: RecordingManifest,
        kind: RecordKind,
        approvals: ImportUploadApprovals,
        pacer: ImportUploadPacer,
        recordInCloud: Bool = false,
        parentInCloud: Bool = false,
        now: Date
    ) -> Decision {
        // Tombstones always go out: they only ever remove data and stop resurrection.
        if manifest.isTombstoned { return .allow }
        let importApproved = approvals.isApproved(manifest.origin?.importBatchID)
        switch kind {
        case .transcript(let provenance):
            if recordInCloud { return .allow }
            if let batch = provenance?.importBatchID, !approvals.isApproved(batch) { return .holdUnapproved }
            if manifest.isBulkImport, !importApproved, !parentInCloud { return .holdUnapproved }
            return .allow
        case .recording:
            if manifest.isBulkImport, !importApproved, !recordInCloud { return .holdUnapproved }
            return .allow
        case .audio(let bytes):
            guard manifest.isBulkImport else { return .allow }
            // Only the hub that approved the batch uploads imported audio, and it does so paced.
            guard importApproved else { return .holdUnapproved }
            if let paused = approvals.pausedUntil, paused > now { return .holdPaced }
            return pacer.canUpload(bytes: bytes, now: now) ? .allow : .holdPaced
        }
    }
}

/// Which CloudKit zones a device fetches automatically. The iPhone fetches `Library` only (metadata and
/// transcripts) and downloads audio on demand for playback — Invariant 3. Imports and library organization
/// (sources, tags, testing marks) live entirely in `Library`, so they never pull audio onto the iPhone.
public enum CloudSyncFetchPolicy {
    public static let libraryZoneName = "Library"
    public static let audioZoneName = "Audio"

    public static func zoneNames(forPhone isPhone: Bool) -> [String] {
        isPhone ? [libraryZoneName] : [libraryZoneName, audioZoneName]
    }
}

extension ImportUploadPacer {
    /// The earliest time `canUpload(bytes:now:)` is true for a file of `bytes` (`now` when it already is). The pacer
    /// only gets more permissive as time passes: the last upload ages past `minimumInterval` and the oldest uploads
    /// leave the rolling hour.
    public func nextAllowedDate(bytes: Int64, now: Date) -> Date {
        if canUpload(bytes: bytes, now: now) { return now }
        let recent = history.filter { now.timeIntervalSince($0.at) < 3_600 }.sorted { $0.at < $1.at }
        var date = now
        if let last = recent.last?.at {
            date = max(date, last.addingTimeInterval(minimumInterval))
        }
        // Hourly budget: wait for the oldest uploads to leave the window until this file fits (or none are left).
        var used = recent.reduce(Int64(0)) { $0 + $1.bytes }
        for upload in recent {
            if used == 0 || used + bytes <= maxBytesPerHour { break }
            used -= upload.bytes
            date = max(date, upload.at.addingTimeInterval(3_600))
        }
        return date
    }
}

extension ImportUploadGate {
    /// When an upload `decide` just held as `.holdPaced` may go: after an approvals pause ends and once the pacer
    /// allows it. `nil` for anything that isn't paced (recordings and transcripts are never paced).
    public static func pacedResumeDate(
        kind: RecordKind,
        approvals: ImportUploadApprovals,
        pacer: ImportUploadPacer,
        now: Date
    ) -> Date? {
        guard case .audio(let bytes) = kind else { return nil }
        var date = pacer.nextAllowedDate(bytes: bytes, now: now)
        if let paused = approvals.pausedUntil, paused > date {
            date = paused
        }
        return date
    }
}

/// The earliest moment any upload held as `.holdPaced` during one batch may go.
public struct ImportPacedResume: Sendable, Equatable {
    public private(set) var earliest: Date?

    public init() {}

    public mutating func note(_ date: Date?) {
        guard let date else { return }
        earliest = min(earliest ?? date, date)
    }
}

/// One pending wake-up for paced import uploads. CloudKit only asks for the next batch when something triggers a
/// sync, so an upload the pacer holds must schedule its own retry for when the pacer allows it; otherwise approved
/// imports sit on the hub until an unrelated change or a relaunch (CBT-39). Keeps a single sleeping task for the
/// earliest requested time (a later request never delays it, an earlier one replaces it), waits at least
/// `minimumDelay` so a clock edge can't spin, and can be cancelled when sync pauses.
public actor ImportUploadResumeTimer {
    public typealias Sleep = @Sendable (TimeInterval) async throws -> Void

    private struct Pending {
        let date: Date
        let token: UUID
        let task: Task<Void, Never>
    }

    private let minimumDelay: TimeInterval
    private let sleep: Sleep
    private let action: @Sendable () async -> Void
    private var pending: Pending?
    public private(set) var firedCount = 0

    public init(
        minimumDelay: TimeInterval = 1,
        sleep: @escaping Sleep = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        action: @escaping @Sendable () async -> Void
    ) {
        self.minimumDelay = minimumDelay
        self.sleep = sleep
        self.action = action
    }

    /// The time the pending wake-up is for, if one is scheduled.
    public var pendingDate: Date? { pending?.date }

    public func schedule(at date: Date, now: Date = Date()) {
        if let pending, pending.date <= date { return }
        pending?.task.cancel()
        let token = UUID()
        let delay = max(minimumDelay, date.timeIntervalSince(now))
        let sleep = self.sleep
        // Detached so callers inside a CKSyncEngineDelegate callback (which sets a private
        // `@TaskLocal` re-entrancy marker) never leak that context into the wake-up action (CBT-50).
        let task = Task.detached { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            await self?.fire(token: token)
        }
        pending = Pending(date: date, token: token, task: task)
    }

    public func cancel() {
        pending?.task.cancel()
        pending = nil
    }

    private func fire(token: UUID) async {
        guard let pending, pending.token == token, !pending.task.isCancelled else { return }
        self.pending = nil
        firedCount += 1
        await action()
    }
}
