import Foundation

public enum RecordingEndReason: String, Codable, Sendable, Equatable, Hashable {
    case userStopped
    case interrupted
    case recovered
}

public struct RecordingManifest: Codable, Sendable, Equatable, Hashable, Identifiable {
    public static let currentSchemaVersion = 2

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
        deletedAt: Date? = nil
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
    }

    public func withTrashedAt(_ date: Date?, modifiedAt: Date? = nil) -> RecordingManifest {
        updating(
            title: title,
            titleModifiedAt: titleModifiedAt,
            trashedAt: date,
            trashedModifiedAt: modifiedAt.map(Self.millisecondRounded)
        )
    }

    public func withTitle(_ title: String?, modifiedAt: Date? = nil) -> RecordingManifest {
        updating(
            title: title,
            titleModifiedAt: modifiedAt.map(Self.millisecondRounded),
            trashedAt: trashedAt,
            trashedModifiedAt: trashedModifiedAt
        )
    }

    private static func millisecondRounded(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000.0).rounded(.towardZero) / 1_000.0)
    }

    private func updating(
        title: String?,
        titleModifiedAt: Date?,
        trashedAt: Date?,
        trashedModifiedAt: Date?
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
            deletedAt: deletedAt
        )
    }

    /// Field-by-field merge for CloudKit conflict resolution:
    /// - `deletedAt` is sticky (once tombstoned, never resurrects)
    /// - `title` and `trashedAt` resolve last-writer-wins via `*ModifiedAt`
    public static func merge(local: RecordingManifest, server: RecordingManifest) -> RecordingManifest {
        if let serverDeleted = server.deletedAt {
            let earliest = local.deletedAt.map { min($0, serverDeleted) } ?? serverDeleted
            return server.strippedTombstone(deletedAt: earliest)
        }
        if let localDeleted = local.deletedAt {
            return local.strippedTombstone(deletedAt: localDeleted)
        }

        let localTitleTime = local.titleModifiedAt ?? .distantPast
        let serverTitleTime = server.titleModifiedAt ?? .distantPast
        let chosenTitle: String?
        let chosenTitleModifiedAt: Date?
        if localTitleTime >= serverTitleTime && local.titleModifiedAt != nil {
            chosenTitle = local.title
            chosenTitleModifiedAt = local.titleModifiedAt
        } else if server.titleModifiedAt != nil {
            chosenTitle = server.title
            chosenTitleModifiedAt = server.titleModifiedAt
        } else {
            chosenTitle = local.title ?? server.title
            chosenTitleModifiedAt = nil
        }

        let localTrashTime = local.trashedModifiedAt ?? local.trashedAt ?? .distantPast
        let serverTrashTime = server.trashedModifiedAt ?? server.trashedAt ?? .distantPast
        let chosenTrashedAt: Date?
        let chosenTrashedModifiedAt: Date?
        if localTrashTime >= serverTrashTime && (local.trashedModifiedAt != nil || local.trashedAt != nil) {
            chosenTrashedAt = local.trashedAt
            chosenTrashedModifiedAt = local.trashedModifiedAt ?? local.trashedAt
        } else if server.trashedModifiedAt != nil || server.trashedAt != nil {
            chosenTrashedAt = server.trashedAt
            chosenTrashedModifiedAt = server.trashedModifiedAt ?? server.trashedAt
        } else {
            chosenTrashedAt = nil
            chosenTrashedModifiedAt = nil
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
            deletedAt: nil
        )
    }

    /// Returns a stripped permanent tombstone manifest preserving only identity and deletion time.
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
