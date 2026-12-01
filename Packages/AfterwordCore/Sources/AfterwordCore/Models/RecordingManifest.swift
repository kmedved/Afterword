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
    public let trashedAt: Date?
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
        trashedAt: Date? = nil,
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
        self.trashedAt = trashedAt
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

    public func withTrashedAt(_ date: Date?) -> RecordingManifest {
        updating(title: title, trashedAt: date)
    }

    public func withTitle(_ title: String?) -> RecordingManifest {
        updating(title: title, trashedAt: trashedAt)
    }

    private func updating(title: String?, trashedAt: Date?) -> RecordingManifest {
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
            trashedAt: trashedAt,
            deletedAt: deletedAt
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
            trashedAt: trashedAt ?? deletedAt,
            deletedAt: deletedAt
        )
    }
}
