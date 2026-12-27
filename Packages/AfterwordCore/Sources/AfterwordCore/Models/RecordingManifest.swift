import Foundation

public enum RecordingEndReason: String, Codable, Sendable, Equatable, Hashable {
    case userStopped
    case interrupted
    case recovered
}

/// What a recording's channels hold. Kept as written, so saving here never loses a layout a newer build adds.
public struct RecordingAudioLayout: RawRepresentable, Codable, Sendable, Equatable, Hashable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// A call recorded on a Mac: left is Me (the microphone), right is everyone else (what the Mac played).
    public static let stereoMeOthers = RecordingAudioLayout(rawValue: "stereo-me-others-v1")
}

public struct RecordingManifest: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// v3 adds optional `origin`, `recordedAt`, `tags`, `testing`, and `captureGroupID`, and later `audioLayout` and
    /// `callApp`. Every v3 field is optional and older builds' synthesized decoders ignore unknown keys, so v1/v2
    /// readers still decode v3 manifests.
    public static let currentSchemaVersion = 3

    public private(set) var schemaVersion: Int
    public private(set) var id: UUID
    public private(set) var createdAt: Date
    public private(set) var sourceDevice: SourceDevice
    public private(set) var audioFilename: String
    public private(set) var durationMs: Int
    public private(set) var audioByteCount: Int64
    public private(set) var audioSHA256: String
    public private(set) var localeIdentifier: String?
    public private(set) var endReason: RecordingEndReason
    public private(set) var continuationOf: UUID?
    public private(set) var title: String?
    public private(set) var titleModifiedAt: Date?
    public private(set) var trashedAt: Date?
    public private(set) var trashedModifiedAt: Date?
    public private(set) var deletedAt: Date?
    /// v3: where the audio came from (nil for Afterword's own captures).
    public private(set) var origin: RecordingOrigin?
    /// v3: evidence for the original capture time (for imports, `createdAt` equals `recordedAt.date`).
    public private(set) var recordedAt: RecordedAtEvidence?
    /// v3: user tags (last-writer-wins on `tagsModifiedAt` as one set).
    public private(set) var tags: [String]?
    public private(set) var tagsModifiedAt: Date?
    /// v3: "Use for testing" mark (last-writer-wins on `testingModifiedAt`). Imports start unmarked.
    public private(set) var testing: Bool?
    public private(set) var testingModifiedAt: Date?
    /// v3: shared by simultaneous captures of the same event on different devices (e.g. Watch + iPhone), which
    /// are kept as separate recordings and shown as one paired row.
    public private(set) var captureGroupID: UUID?
    /// v3: what each channel holds, for a recorded call. Nil for one voice track, mono or not. A build without this
    /// field mixes the channels and gets a correct transcript without speakers.
    public private(set) var audioLayout: RecordingAudioLayout?
    /// v3: the bundle ID of the app the call was in (`CallSource`), when one was detected.
    public private(set) var callApp: String?

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        id: UUID,
        createdAt: Date,
        sourceDevice: SourceDevice,
        audioFilename: String,
        durationMs: Int,
        audioByteCount: Int64,
        audioSHA256: String,
        localeIdentifier: String? = nil,
        endReason: RecordingEndReason = .userStopped,
        continuationOf: UUID? = nil,
        title: String? = nil,
        titleModifiedAt: Date? = nil,
        trashedAt: Date? = nil,
        trashedModifiedAt: Date? = nil,
        deletedAt: Date? = nil,
        origin: RecordingOrigin? = nil,
        recordedAt: RecordedAtEvidence? = nil,
        tags: [String]? = nil,
        tagsModifiedAt: Date? = nil,
        testing: Bool? = nil,
        testingModifiedAt: Date? = nil,
        captureGroupID: UUID? = nil,
        audioLayout: RecordingAudioLayout? = nil,
        callApp: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.createdAt = createdAt
        self.sourceDevice = sourceDevice
        self.audioFilename = audioFilename
        self.durationMs = max(0, durationMs)
        self.audioByteCount = max(0, audioByteCount)
        self.audioSHA256 = audioSHA256.lowercased()
        self.localeIdentifier = localeIdentifier
        self.endReason = endReason
        self.continuationOf = continuationOf
        self.title = title
        self.titleModifiedAt = titleModifiedAt
        self.trashedAt = trashedAt
        self.trashedModifiedAt = trashedModifiedAt
        self.deletedAt = deletedAt
        self.origin = origin
        self.recordedAt = recordedAt
        setTags(tags)
        self.tagsModifiedAt = tagsModifiedAt
        self.testing = testing
        self.testingModifiedAt = testingModifiedAt
        self.captureGroupID = captureGroupID
        self.audioLayout = audioLayout
        self.callApp = callApp
    }

    /// A call recorded on a Mac, with Me and the others on a channel each.
    public var isCall: Bool {
        audioLayout == .stereoMeOthers
    }

    /// The source shown in the library: the origin app, or Afterword for its own captures.
    public var originApp: RecordingOriginApp {
        origin?.app ?? .afterword
    }

    /// Created by a bulk import batch: never auto-transcribed, never uploaded until the batch is approved.
    public var isBulkImport: Bool {
        origin?.isBulkImport ?? false
    }

    /// The microphone device, falling back to `sourceDevice` for Afterword's own captures.
    public var captureDevice: CaptureDevice {
        if let origin { return origin.captureDevice }
        return CaptureDevice(sourceDevice)
    }

    public var isMarkedForTesting: Bool {
        testing ?? false
    }

    public var durationSeconds: TimeInterval {
        TimeInterval(durationMs) / 1000.0
    }

    public var isTrashed: Bool {
        trashedAt != nil && deletedAt == nil
    }

    public var isTombstoned: Bool {
        deletedAt != nil
    }

    public var isLive: Bool {
        trashedAt == nil && deletedAt == nil
    }

    public var hasSafeAudioFilename: Bool {
        guard !audioFilename.isEmpty,
              !audioFilename.contains("/"),
              !audioFilename.contains("\\"),
              audioFilename != ".",
              audioFilename != ".." else {
            return false
        }
        let ext = (audioFilename as NSString).pathExtension.lowercased()
        return AudioCaptureConfiguration.allowedExtensions.contains(ext)
            || AudioCaptureConfiguration.archivalImportExtensions.contains(ext)
    }

    /// `modifiedAt` always advances past the previous edit of the same field (by at least 1 ms), so a later edit
    /// never loses a last-writer-wins merge because of clock skew or same-millisecond edits.
    public func withTrashedAt(_ date: Date?, modifiedAt: Date? = nil) -> RecordingManifest {
        var copy = self
        copy.trashedAt = date
        copy.trashedModifiedAt = modifiedAt.map { Self.monotonic($0, after: trashedModifiedAt ?? trashedAt) }
        return copy
    }

    public func withTitle(_ title: String?, modifiedAt: Date? = nil) -> RecordingManifest {
        var copy = self
        copy.title = title
        copy.titleModifiedAt = modifiedAt.map { Self.monotonic($0, after: titleModifiedAt) }
        return copy
    }

    public func withTags(_ newTags: [String], modifiedAt: Date) -> RecordingManifest {
        var copy = self
        copy.setTags(newTags)
        copy.tagsModifiedAt = Self.monotonic(modifiedAt, after: tagsModifiedAt)
        return copy
    }

    public func withTesting(_ marked: Bool, modifiedAt: Date) -> RecordingManifest {
        var copy = self
        copy.testing = marked
        copy.testingModifiedAt = Self.monotonic(modifiedAt, after: testingModifiedAt)
        return copy
    }

    /// Adds sources and alternative titles donated by duplicate copies (grow-only; no timestamps needed).
    public func withOriginDonations(alsoIn: [RecordingOriginApp], alternateTitles: [AttributedTitle]) -> RecordingManifest {
        var copy = self
        copy.origin = (origin ?? RecordingOrigin(app: .afterword, captureDevice: CaptureDevice(sourceDevice)))
            .adding(alsoIn: alsoIn, alternateTitles: alternateTitles)
        return copy
    }

    private mutating func setTags(_ newTags: [String]?) {
        let normalized = RecordingTags.normalized(newTags ?? [])
        tags = normalized.isEmpty ? nil : normalized
    }

    static func millisecondRounded(_ date: Date) -> Date {
        AfterwordJSONCoding.millisecondRounded(date)
    }

    static func monotonic(_ date: Date, after previous: Date?) -> Date {
        let rounded = millisecondRounded(date)
        guard let previous else { return rounded }
        return max(rounded, millisecondRounded(previous.addingTimeInterval(0.001)))
    }

    /// Last writer wins at millisecond precision; `tie` decides equal (or missing) times without looking at which
    /// side is which, so merge(a, b) == merge(b, a) and both devices converge without ping-pong.
    private static func newer<Value>(
        _ local: (value: Value, at: Date?), _ server: (value: Value, at: Date?), tie: (Value, Value) -> Value
    ) -> (value: Value, at: Date?) {
        let localTime = local.at.map(millisecondRounded), serverTime = server.at.map(millisecondRounded)
        guard localTime == serverTime else {
            return (localTime ?? .distantPast) > (serverTime ?? .distantPast) ? local : server
        }
        return (tie(local.value, server.value), earlier(local.at, server.at))
    }

    private static func earlier(_ a: Date?, _ b: Date?) -> Date? {
        [a, b].compactMap { $0 }.min()
    }

    /// Field-by-field merge for CloudKit conflict resolution:
    /// - `deletedAt` is sticky (once tombstoned, never resurrects)
    /// - `title`, `trashedAt`, `tags` (one set) and `testing` resolve last-writer-wins via their `*ModifiedAt`
    /// - v3: `origin` identity is write-once and its `alsoIn` / `alternateTitles` lists are unioned;
    ///   `recordedAt`, `captureGroupID`, `audioLayout` and `callApp` are write-once (server first)
    public static func merge(local: RecordingManifest, server: RecordingManifest) -> RecordingManifest {
        if let serverDeleted = server.deletedAt {
            return server.strippedTombstone(deletedAt: min(local.deletedAt ?? serverDeleted, serverDeleted))
        }
        if let localDeleted = local.deletedAt {
            return local.strippedTombstone(deletedAt: localDeleted)
        }
        var merged = server
        merged.schemaVersion = max(local.schemaVersion, server.schemaVersion)
        if merged.audioFilename.isEmpty { merged.audioFilename = local.audioFilename }
        if merged.durationMs == 0 { merged.durationMs = local.durationMs }
        if merged.audioByteCount == 0 { merged.audioByteCount = local.audioByteCount }
        if merged.audioSHA256.isEmpty { merged.audioSHA256 = local.audioSHA256 }
        merged.localeIdentifier = server.localeIdentifier ?? local.localeIdentifier
        merged.continuationOf = server.continuationOf ?? local.continuationOf
        merged.recordedAt = server.recordedAt ?? local.recordedAt
        merged.captureGroupID = server.captureGroupID ?? local.captureGroupID
        merged.audioLayout = server.audioLayout ?? local.audioLayout
        merged.callApp = server.callApp ?? local.callApp
        merged.origin = RecordingOrigin.merge(server.origin, local.origin)

        // A present title beats a missing one, then the greater one wins.
        (merged.title, merged.titleModifiedAt) = newer(
            (local.title, local.titleModifiedAt), (server.title, server.titleModifiedAt)
        ) { [$0, $1].compactMap { $0 }.max() }
        // On a tie the trashed state wins (restoring again is one tap; a lost trash would resurface a recording).
        (merged.trashedAt, merged.trashedModifiedAt) = newer(
            (local.trashedAt, local.trashedModifiedAt ?? local.trashedAt),
            (server.trashedAt, server.trashedModifiedAt ?? server.trashedAt), tie: earlier
        )
        let tags = newer((local.tags, local.tagsModifiedAt), (server.tags, server.tagsModifiedAt)) { ($0 ?? []) + ($1 ?? []) }
        merged.setTags(tags.value)
        merged.tagsModifiedAt = tags.at
        // A tie resolves to unmarked (privacy-safe: a recording is only ever excerpted for tests when someone
        // deliberately marked it).
        (merged.testing, merged.testingModifiedAt) = newer(
            (local.testing, local.testingModifiedAt), (server.testing, server.testingModifiedAt)
        ) { a, b in a.map { $0 && b ?? true } ?? b }
        return merged
    }

    /// Equal at the millisecond precision CloudKit and the JSON files keep, whichever schema version wrote each.
    public func isSameContent(as other: RecordingManifest) -> Bool {
        func comparable(_ manifest: RecordingManifest) -> RecordingManifest {
            var copy = manifest
            copy.schemaVersion = 0
            copy.createdAt = Self.millisecondRounded(copy.createdAt)
            for key in [\Self.titleModifiedAt, \.trashedAt, \.trashedModifiedAt, \.deletedAt, \.tagsModifiedAt, \.testingModifiedAt] {
                copy[keyPath: key] = copy[keyPath: key].map(Self.millisecondRounded)
            }
            return copy
        }
        return comparable(self) == comparable(other)
    }

    /// Returns a stripped permanent tombstone manifest preserving only identity and deletion time.
    /// v3 fields (origin, tags, dates) are stripped too: the hub's permanent import ledger, not the tombstone,
    /// is what stops a deleted import from being imported again.
    public func strippedTombstone(deletedAt: Date) -> RecordingManifest {
        RecordingManifest(
            schemaVersion: schemaVersion,
            id: id,
            createdAt: createdAt,
            sourceDevice: sourceDevice,
            audioFilename: "",
            durationMs: 0,
            audioByteCount: 0,
            audioSHA256: "",
            localeIdentifier: nil,
            endReason: endReason,
            continuationOf: nil,
            title: nil,
            titleModifiedAt: nil,
            trashedAt: trashedAt ?? deletedAt,
            trashedModifiedAt: trashedModifiedAt ?? deletedAt,
            deletedAt: deletedAt
        )
    }
}
