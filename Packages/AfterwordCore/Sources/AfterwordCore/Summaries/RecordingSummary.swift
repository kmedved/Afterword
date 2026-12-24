import CryptoKit
import Foundation

/// The kinds of summary a recording can have, one of each.
public enum SummaryPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case concise
    case detailed
    case actionItems = "action-items"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .concise: "Concise"
        case .detailed: "Detailed"
        case .actionItems: "Action Items"
        }
    }

    public var symbol: String {
        switch self {
        case .concise: "text.alignleft"
        case .detailed: "list.bullet.rectangle"
        case .actionItems: "checklist"
        }
    }
}

/// An AI summary of one recording's transcript, made on demand. Stored at `Recordings/<id>/summaries/<preset>.json`
/// and synced as the `Summary` record `sum-<uuid>-<preset>` in the `Library` zone.
public struct RecordingSummary: Codable, Sendable, Equatable, Hashable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let recordingId: UUID
    public let preset: SummaryPreset
    /// Markdown.
    public let text: String
    public let generatedAt: Date
    /// `SummaryProvider.id` of what wrote it, e.g. `apple-intelligence`, `cloud:gemini-3.5-flash-lite`, `local-llm`.
    public let provider: String
    /// The model's name as shown to the user.
    public let providerName: String
    /// The engine of the transcript it summarizes.
    public let sourceEngine: String
    /// `SummaryInput.hash` of that transcript when it was summarized: it changes with a re-transcription, a rename
    /// or a speaker fix-up, which makes the summary stale.
    public let sourceHash: String

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        recordingId: UUID,
        preset: SummaryPreset,
        text: String,
        generatedAt: Date,
        provider: String,
        providerName: String,
        sourceEngine: String,
        sourceHash: String
    ) {
        self.schemaVersion = schemaVersion
        self.recordingId = recordingId
        self.preset = preset
        self.text = text
        self.generatedAt = generatedAt
        self.provider = provider
        self.providerName = providerName
        self.sourceEngine = sourceEngine
        self.sourceHash = sourceHash
    }

    /// True when the transcript it summarizes is gone or has changed since.
    public func isStale(in recording: StoredRecording) -> Bool {
        guard let transcript = recording.transcriptsByEngine[sourceEngine] else { return true }
        return SummaryInput.hash(of: transcript) != sourceHash
    }
}

/// The text a summary is made from: one line per speaker turn (consecutive segments of one speaker) with its start
/// time and the speaker's name as the user sees it (after renames and fix-ups), or one line per segment without
/// speakers. Only this text is ever sent, never audio.
public enum SummaryInput {
    public static func lines(of transcript: Transcript) -> [String] {
        var lines: [String] = []
        var turnSpeaker: String?
        for segment in transcript.segments {
            let text = segment.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let speaker = transcript.speaker(of: segment)
            if let speaker, speaker == turnSpeaker, !lines.isEmpty {
                lines[lines.count - 1] += " " + text
                continue
            }
            turnSpeaker = speaker
            let name = speaker.map { "\(transcript.displaySpeakerName(for: $0)): " } ?? ""
            lines.append("[\(segment.formattedStartTimestamp)] \(name)\(text)")
        }
        return lines
    }

    /// SHA-256 (hex) of the input text, with the engine and model it came from.
    public static func hash(of transcript: Transcript) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("\(transcript.engine)\n\(transcript.model ?? "")\n".utf8))
        for line in lines(of: transcript) {
            hasher.update(data: Data(line.utf8))
            hasher.update(data: Data([0x0A]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
