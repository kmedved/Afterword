import Foundation

public struct TranscriptSegment: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// Stable ordinal position within the owning `Transcript`.
    public let index: Int
    public let startMs: Int
    public let endMs: Int
    public let text: String
    public let speaker: String?

    public var id: Int { index }

    public init(
        index: Int = 0,
        startMs: Int,
        endMs: Int,
        text: String,
        speaker: String? = nil
    ) {
        self.index = max(0, index)
        let clampedStart = max(0, startMs)
        self.startMs = clampedStart
        self.endMs = max(clampedStart, endMs)
        self.text = text
        self.speaker = speaker
    }

    public var startSeconds: TimeInterval {
        TimeInterval(startMs) / 1000.0
    }

    public var endSeconds: TimeInterval {
        TimeInterval(endMs) / 1000.0
    }

    public var formattedStartTimestamp: String {
        Self.formatTimestamp(milliseconds: startMs)
    }

    public static func formatTimestamp(milliseconds: Int) -> String {
        let totalSeconds = max(0, milliseconds) / 1000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

public struct Transcript: Codable, Sendable, Equatable, Hashable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let recordingId: UUID
    public let engine: String
    public let model: String?
    public let localeIdentifier: String
    public let completedAt: Date
    public let segments: [TranscriptSegment]

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        recordingId: UUID,
        engine: String,
        model: String? = nil,
        localeIdentifier: String,
        completedAt: Date,
        segments: [TranscriptSegment]
    ) {
        self.schemaVersion = schemaVersion
        self.recordingId = recordingId
        self.engine = engine
        self.model = model
        self.localeIdentifier = localeIdentifier
        self.completedAt = completedAt
        self.segments = segments.enumerated().map { offset, segment in
            TranscriptSegment(
                index: offset,
                startMs: segment.startMs,
                endMs: segment.endMs,
                text: segment.text,
                speaker: segment.speaker
            )
        }
    }

    public var plainText: String {
        segments
            .map(\.text)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    public var timestampedText: String {
        segments
            .compactMap { segment -> String? in
                let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                if let speaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !speaker.isEmpty {
                    return "[\(segment.formattedStartTimestamp)] \(speaker): \(trimmed)"
                }
                return "[\(segment.formattedStartTimestamp)] \(trimmed)"
            }
            .joined(separator: "\n")
    }

    public var srtText: String {
        segments.enumerated().compactMap { offset, segment -> String? in
            let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let start = Self.formatSubtitleTimestamp(milliseconds: segment.startMs, decimalSeparator: ",")
            let end = Self.formatSubtitleTimestamp(milliseconds: max(segment.endMs, segment.startMs + 100), decimalSeparator: ",")
            let body = if let speaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
                "[\(speaker)]: \(trimmed)"
            } else {
                trimmed
            }
            return "\(offset + 1)\n\(start) --> \(end)\n\(body)"
        }
        .joined(separator: "\n\n")
    }

    public var vttText: String {
        let cues = segments.compactMap { segment -> String? in
            let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let start = Self.formatSubtitleTimestamp(milliseconds: segment.startMs, decimalSeparator: ".")
            let end = Self.formatSubtitleTimestamp(milliseconds: max(segment.endMs, segment.startMs + 100), decimalSeparator: ".")
            let body = if let speaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
                "<v \(speaker)>\(trimmed)</v>"
            } else {
                trimmed
            }
            return "\(start) --> \(end)\n\(body)"
        }
        .joined(separator: "\n\n")
        return cues.isEmpty ? "WEBVTT\n" : "WEBVTT\n\n\(cues)\n"
    }

    private static func formatSubtitleTimestamp(milliseconds: Int, decimalSeparator: String) -> String {
        let clamped = max(0, milliseconds)
        let hours = clamped / 3_600_000
        let minutes = (clamped % 3_600_000) / 60_000
        let seconds = (clamped % 60_000) / 1_000
        let ms = clamped % 1_000
        return String(format: "%02d:%02d:%02d%@%03d", hours, minutes, seconds, decimalSeparator, ms)
    }

    public func matches(searchQuery: String) -> Bool {
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        return segments.contains { segment in
            segment.text.localizedCaseInsensitiveContains(needle)
        }
    }
}
