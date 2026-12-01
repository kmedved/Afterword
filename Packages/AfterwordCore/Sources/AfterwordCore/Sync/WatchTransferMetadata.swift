import Foundation

/// Versioned WatchConnectivity transfer metadata carrying the canonical JSON-encoded manifest.
public struct WatchTransferMetadata: Sendable, Equatable {
    public static let currentVersion = 1

    public enum Keys {
        public static let version = "v"
        public static let manifestData = "manifest"
    }

    public let version: Int
    public let manifest: RecordingManifest

    public init(version: Int = Self.currentVersion, manifest: RecordingManifest) {
        self.version = version
        self.manifest = manifest
    }

    public func toPropertyListDictionary() throws -> [String: Any] {
        let manifestData = try AfterwordJSONCoding.makeEncoder().encode(manifest)
        return [
            Keys.version: version,
            Keys.manifestData: manifestData
        ]
    }

    public init?(propertyListDictionary dict: [String: Any]) {
        let version = (dict[Keys.version] as? Int)
            ?? (dict[Keys.version] as? NSNumber)?.intValue
        guard let version, version == Self.currentVersion,
              let manifestData = dict[Keys.manifestData] as? Data,
              let manifest = try? AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: manifestData) else {
            return nil
        }
        self.version = version
        self.manifest = manifest
    }
}

/// Application-level per-recording receipt sent from iPhone to Watch via `WCSession.transferUserInfo`
/// only after durable local commit and SHA-256 verification.
public struct WatchTransferAck: Codable, Sendable, Equatable, Hashable {
    public enum Keys {
        public static let messageType = "type"
        public static let ackTypeValue = "recordingAck"
        public static let recordingId = "recordingId"
        public static let audioSHA256 = "audioSHA256"
        public static let receivedAtEpochMs = "receivedAtEpochMs"
    }

    public let recordingId: UUID
    public let audioSHA256: String
    public let receivedAt: Date

    public init(recordingId: UUID, audioSHA256: String, receivedAt: Date = Date()) {
        self.recordingId = recordingId
        self.audioSHA256 = audioSHA256.lowercased()
        self.receivedAt = receivedAt
    }

    public func toUserInfo() -> [String: Any] {
        [
            Keys.messageType: Keys.ackTypeValue,
            Keys.recordingId: recordingId.uuidString,
            Keys.audioSHA256: audioSHA256,
            Keys.receivedAtEpochMs: Int64((receivedAt.timeIntervalSince1970 * 1000.0).rounded())
        ]
    }

    public init?(userInfo: [String: Any]) {
        guard (userInfo[Keys.messageType] as? String) == Keys.ackTypeValue,
              let idString = userInfo[Keys.recordingId] as? String,
              let recordingId = UUID(uuidString: idString),
              let sha256 = userInfo[Keys.audioSHA256] as? String,
              AudioDigest.isValidSHA256Hex(sha256) else {
            return nil
        }

        let epochMs = (userInfo[Keys.receivedAtEpochMs] as? Int64)
            ?? (userInfo[Keys.receivedAtEpochMs] as? NSNumber)?.int64Value
        let receivedAt = epochMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000.0) } ?? Date()

        self.recordingId = recordingId
        self.audioSHA256 = sha256.lowercased()
        self.receivedAt = receivedAt
    }
}
