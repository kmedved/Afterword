import Foundation

public enum RecordingEndReason: String, Codable, Sendable, Equatable, Hashable {
    case userStopped
    case interrupted
    case recovered
}

public struct RecordingManifest: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// v3 adds optional `origin`, `recordedAt`, `tags`, `testing`, and `captureGroupID`. Every v3 field is optional
    /// and older builds' synthesized decoders ignore unknown keys, so v1/v2 readers still decode v3 manifests.
    public static let currentSchemaVersion = 3

    public let schemaVersion: Int
    public let id: UUID
    public let createdAt: Date
    public let sourceDevice: SourceDevice
    public let audioFilename: String
    public let durationMs: Int
    public let audioByteCount: Int64
    public let audioSHA256: String
    public let localeIdentifier: String?
    public let endReason: RecordingEndReason
    public let continuationOf: UUID?
    public let title: String?
    public let titleModifiedAt: Date?
    public let trashedAt: Date?
    public let trashedModifiedAt: Date?
    public let deletedAt: Date?
    /// v3: where the audio came from (nil for Afterword's own captures).
    public let origin: RecordingOrigin?
    /// v3: evidence for the original capture time (for imports, `createdAt` equals `recordedAt.date`).
    public let recordedAt: RecordedAtEvidence?
    /// v3: user tags (last-writer-wins on `tagsModifiedAt` as one set).
    public let tags: [String]?
    public let tagsModifiedAt: Date?
    /// v3: "Use for testing" mark (last-writer-wins on `testingModifiedAt`). Imports start unmarked.
    public let testing: Bool?
    public let testingModifiedAt: Date?
    /// v3: shared by simultaneous captures of the same event on different devices (e.g. Watch + iPhone), which
    /// are kept as separate recordings and shown as one paired row.
    public let captureGroupID: UUID?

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
        captureGroupID: UUID? = nil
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
        let normalizedTags = RecordingTags.normalized(tags ?? [])
        self.tags = normalizedTags.isEmpty ? nil : normalizedTags
        self.tagsModifiedAt = tagsModifiedAt
        self.testing = testing
        self.testingModifiedAt = testingModifiedAt
        self.captureGroupID = captureGroupID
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

    public var preferredLocale: Locale? {
        guard let localeIdentifier, !localeIdentifier.isEmpty else {
            return nil
        }
        return Locale(identifier: localeIdentifier)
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

    /// `modifiedAt` always advances past the previous trash/restore edit (by at least 1 ms), so a later edit
    /// never loses a last-writer-wins merge because of clock skew or same-millisecond edits.
    public func withTrashedAt(_ date: Date?, modifiedAt: Date? = nil) -> RecordingManifest {
        updating(
            title: title,
            titleModifiedAt: titleModifiedAt,
            trashedAt: date,
            trashedModifiedAt: modifiedAt.map {
                Self.monotonic($0, after: trashedModifiedAt ?? trashedAt)
            }
        )
    }

    public func withTitle(_ title: String?, modifiedAt: Date? = nil) -> RecordingManifest {
        updating(
            title: title,
            titleModifiedAt: modifiedAt.map { Self.monotonic($0, after: titleModifiedAt) },
            trashedAt: trashedAt,
            trashedModifiedAt: trashedModifiedAt
        )
    }

    static func millisecondRounded(_ date: Date) -> Date {
        AfterwordJSONCoding.millisecondRounded(date)
    }

    static func monotonic(_ date: Date, after previous: Date?) -> Date {
        let rounded = millisecondRounded(date)
        guard let previous else { return rounded }
        return max(rounded, millisecondRounded(previous.addingTimeInterval(0.001)))
    }

    /// Deterministic, order-independent choice between two values: a present value beats a missing one, and
    /// between two present values the greater one wins.
    private static func valueTieBreak(_ lhs: String?, _ rhs: String?) -> String? {
        switch (lhs, rhs) {
        case let (l?, r?): return max(l, r)
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }

    public func withTags(_ newTags: [String], modifiedAt: Date) -> RecordingManifest {
        updating(
            title: title,
            titleModifiedAt: titleModifiedAt,
            trashedAt: trashedAt,
            trashedModifiedAt: trashedModifiedAt,
            tags: newTags,
            tagsModifiedAt: Self.monotonic(modifiedAt, after: tagsModifiedAt)
        )
    }

    public func withTesting(_ marked: Bool, modifiedAt: Date) -> RecordingManifest {
        updating(
            title: title,
            titleModifiedAt: titleModifiedAt,
            trashedAt: trashedAt,
            trashedModifiedAt: trashedModifiedAt,
            testing: marked,
            testingModifiedAt: Self.monotonic(modifiedAt, after: testingModifiedAt)
        )
    }

    /// Adds sources and alternative titles donated by duplicate copies (grow-only; no timestamps needed).
    public func withOriginDonations(alsoIn: [RecordingOriginApp], alternateTitles: [AttributedTitle]) -> RecordingManifest {
        let base = origin ?? RecordingOrigin(app: .afterword, captureDevice: CaptureDevice(sourceDevice))
        return updating(
            title: title,
            titleModifiedAt: titleModifiedAt,
            trashedAt: trashedAt,
            trashedModifiedAt: trashedModifiedAt,
            origin: .some(base.adding(alsoIn: alsoIn, alternateTitles: alternateTitles))
        )
    }

    private func updating(
        title: String?,
        titleModifiedAt: Date?,
        trashedAt: Date?,
        trashedModifiedAt: Date?,
        tags newTags: [String]?? = nil,
        tagsModifiedAt newTagsModifiedAt: Date?? = nil,
        testing newTesting: Bool?? = nil,
        testingModifiedAt newTestingModifiedAt: Date?? = nil,
        origin newOrigin: RecordingOrigin?? = nil
    ) -> RecordingManifest {
        RecordingManifest(
            schemaVersion: schemaVersion,
            id: id,
            createdAt: createdAt,
            sourceDevice: sourceDevice,
            audioFilename: audioFilename,
            durationMs: durationMs,
            audioByteCount: audioByteCount,
            audioSHA256: audioSHA256,
            localeIdentifier: localeIdentifier,
            endReason: endReason,
            continuationOf: continuationOf,
            title: title,
            titleModifiedAt: titleModifiedAt,
            trashedAt: trashedAt,
            trashedModifiedAt: trashedModifiedAt,
            deletedAt: deletedAt,
            origin: newOrigin ?? origin,
            recordedAt: recordedAt,
            tags: newTags ?? tags,
            tagsModifiedAt: newTagsModifiedAt ?? tagsModifiedAt,
            testing: newTesting ?? testing,
            testingModifiedAt: newTestingModifiedAt ?? testingModifiedAt,
            captureGroupID: captureGroupID
        )
    }

    /// Field-by-field merge for CloudKit conflict resolution:
    /// - `deletedAt` is sticky (once tombstoned, never resurrects)
    /// - `title` and `trashedAt` resolve last-writer-wins via `*ModifiedAt`
    /// - v3: `tags` (one set) and `testing` resolve last-writer-wins via their `*ModifiedAt`; `origin` identity is
    ///   write-once and its `alsoIn` / `alternateTitles` lists are unioned; `recordedAt` and `captureGroupID`
    ///   are write-once (server first)
    public static func merge(local: RecordingManifest, server: RecordingManifest) -> RecordingManifest {
        if let serverDeleted = server.deletedAt {
            let earliest = local.deletedAt.map { min($0, serverDeleted) } ?? serverDeleted
            return server.strippedTombstone(deletedAt: earliest)
        }
        if let localDeleted = local.deletedAt {
            return local.strippedTombstone(deletedAt: localDeleted)
        }

        // Title: last-writer-wins on `titleModifiedAt`. Ties (equal times, or no times at all on either side)
        // resolve by value, so merge(a, b) == merge(b, a) and both devices converge without ping-pong.
        let chosenTitle: String?
        let chosenTitleModifiedAt: Date?
        let localTitleTime = local.titleModifiedAt.map(millisecondRounded)
        let serverTitleTime = server.titleModifiedAt.map(millisecondRounded)
        if localTitleTime != serverTitleTime {
            let localWins = (localTitleTime ?? .distantPast) > (serverTitleTime ?? .distantPast)
            chosenTitle = localWins ? local.title : server.title
            chosenTitleModifiedAt = localWins ? local.titleModifiedAt : server.titleModifiedAt
        } else {
            chosenTitle = valueTieBreak(local.title, server.title)
            chosenTitleModifiedAt = [local.titleModifiedAt, server.titleModifiedAt].compactMap { $0 }.min()
        }

        // Trash: last-writer-wins on the trash/restore edit time. On a tie the trashed state wins (restoring
        // again is one tap; a lost trash would resurface a recording), with the earliest `trashedAt`.
        let localTrashStamp = local.trashedModifiedAt ?? local.trashedAt
        let serverTrashStamp = server.trashedModifiedAt ?? server.trashedAt
        let localTrashTime = localTrashStamp.map(millisecondRounded)
        let serverTrashTime = serverTrashStamp.map(millisecondRounded)
        let chosenTrashedAt: Date?
        let chosenTrashedModifiedAt: Date?
        if localTrashTime != serverTrashTime {
            let localWins = (localTrashTime ?? .distantPast) > (serverTrashTime ?? .distantPast)
            let winner = localWins ? local : server
            chosenTrashedAt = winner.trashedAt
            chosenTrashedModifiedAt = winner.trashedModifiedAt ?? winner.trashedAt
        } else {
            chosenTrashedAt = [local.trashedAt, server.trashedAt].compactMap { $0 }.min()
            chosenTrashedModifiedAt = [localTrashStamp, serverTrashStamp].compactMap { $0 }.min()
        }

        // Tags: last-writer-wins on `tagsModifiedAt` as one set; a tie (or no times) unions both sides so
        // merge(a, b) == merge(b, a).
        let chosenTags: [String]?
        let chosenTagsModifiedAt: Date?
        let localTagsTime = local.tagsModifiedAt.map(millisecondRounded)
        let serverTagsTime = server.tagsModifiedAt.map(millisecondRounded)
        if localTagsTime != serverTagsTime {
            let localWins = (localTagsTime ?? .distantPast) > (serverTagsTime ?? .distantPast)
            chosenTags = localWins ? local.tags : server.tags
            chosenTagsModifiedAt = localWins ? local.tagsModifiedAt : server.tagsModifiedAt
        } else {
            chosenTags = (local.tags ?? []) + (server.tags ?? [])
            chosenTagsModifiedAt = [local.tagsModifiedAt, server.tagsModifiedAt].compactMap { $0 }.min()
        }

        // Testing mark: last-writer-wins on `testingModifiedAt`; a tie resolves to unmarked (privacy-safe: a
        // recording is only ever excerpted for tests when someone deliberately marked it).
        let chosenTesting: Bool?
        let chosenTestingModifiedAt: Date?
        let localTestingTime = local.testingModifiedAt.map(millisecondRounded)
        let serverTestingTime = server.testingModifiedAt.map(millisecondRounded)
        if localTestingTime != serverTestingTime {
            let localWins = (localTestingTime ?? .distantPast) > (serverTestingTime ?? .distantPast)
            chosenTesting = localWins ? local.testing : server.testing
            chosenTestingModifiedAt = localWins ? local.testingModifiedAt : server.testingModifiedAt
        } else {
            let both = [local.testing, server.testing].compactMap { $0 }
            chosenTesting = both.isEmpty ? nil : both.allSatisfy { $0 }
            chosenTestingModifiedAt = [local.testingModifiedAt, server.testingModifiedAt].compactMap { $0 }.min()
        }

        return RecordingManifest(
            schemaVersion: max(local.schemaVersion, server.schemaVersion),
            id: server.id,
            createdAt: server.createdAt,
            sourceDevice: server.sourceDevice,
            audioFilename: server.audioFilename.isEmpty ? local.audioFilename : server.audioFilename,
            durationMs: server.durationMs > 0 ? server.durationMs : local.durationMs,
            audioByteCount: server.audioByteCount > 0 ? server.audioByteCount : local.audioByteCount,
            audioSHA256: server.audioSHA256.isEmpty ? local.audioSHA256 : server.audioSHA256,
            localeIdentifier: server.localeIdentifier ?? local.localeIdentifier,
            endReason: server.endReason,
            continuationOf: server.continuationOf ?? local.continuationOf,
            title: chosenTitle,
            titleModifiedAt: chosenTitleModifiedAt,
            trashedAt: chosenTrashedAt,
            trashedModifiedAt: chosenTrashedModifiedAt,
            deletedAt: nil,
            origin: RecordingOrigin.merge(server.origin, local.origin),
            recordedAt: server.recordedAt ?? local.recordedAt,
            tags: chosenTags,
            tagsModifiedAt: chosenTagsModifiedAt,
            testing: chosenTesting,
            testingModifiedAt: chosenTestingModifiedAt,
            captureGroupID: server.captureGroupID ?? local.captureGroupID
        )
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
