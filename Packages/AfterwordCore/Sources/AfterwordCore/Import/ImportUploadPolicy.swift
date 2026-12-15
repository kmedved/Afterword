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
