import Foundation

public struct RecordingStoreLayout: Sendable, Equatable, Hashable {
    public static let recordingsDirectoryName = "Recordings"
    public static let transcriptsDirectoryName = "transcripts"
    public static let summariesDirectoryName = "summaries"
    public static let manifestFilename = "manifest.json"

    public let rootURL: URL

    public var recordingsDirectoryURL: URL {
        rootURL.appendingPathComponent(Self.recordingsDirectoryName, isDirectory: true)
    }

    public func recordingDirectoryURL(for id: UUID) -> URL {
        recordingsDirectoryURL.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    public func manifestURL(for id: UUID) -> URL {
        recordingDirectoryURL(for: id).appendingPathComponent(Self.manifestFilename, isDirectory: false)
    }

    /// Held while a recording's files are read and rewritten (`FileRecordingRepository`). Outside its folder, which a
    /// purge empties, and never deleted: a lock file replaced while someone holds it locks nothing.
    public func recordingLockURL(for id: UUID) -> URL {
        rootURL.appendingPathComponent("RecordingLocks", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).lock", isDirectory: false)
    }

    public func transcriptsDirectoryURL(for id: UUID) -> URL {
        recordingDirectoryURL(for: id).appendingPathComponent(Self.transcriptsDirectoryName, isDirectory: true)
    }

    public func transcriptURL(for id: UUID, engineKey: String) -> URL {
        let safeKey = Self.sanitizeEngineKey(engineKey)
        return transcriptsDirectoryURL(for: id).appendingPathComponent("\(safeKey).json", isDirectory: false)
    }

    public func summariesDirectoryURL(for id: UUID) -> URL {
        recordingDirectoryURL(for: id).appendingPathComponent(Self.summariesDirectoryName, isDirectory: true)
    }

    public func summaryURL(for id: UUID, preset: SummaryPreset) -> URL {
        summariesDirectoryURL(for: id).appendingPathComponent("\(preset.rawValue).json", isDirectory: false)
    }

    public func audioURL(for id: UUID, filename: String) -> URL {
        recordingDirectoryURL(for: id).appendingPathComponent(filename, isDirectory: false)
    }

    public static func sanitizeEngineKey(_ rawKey: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = rawKey.unicodeScalars.map { scalar in
            allowed.contains(scalar) ? Character(scalar) : "_"
        }
        let cleaned = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return cleaned.isEmpty ? "unknown" : cleaned
    }
}
