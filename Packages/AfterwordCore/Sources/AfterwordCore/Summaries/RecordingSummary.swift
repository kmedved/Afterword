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

/// Cleans up a short topic title returned by an LLM (plain 4–7 word title, no quotes, Markdown, or preamble).
public enum SummaryTitle {
    public static let maxLength = 100

    public static func sanitize(_ raw: String) -> String? {
        let firstLine = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard var title = firstLine else { return nil }

        // Strip leading Markdown heading markers (`#`, `##`, …) or list bullets (`- `, `* `, `• `),
        // without eating `**bold**` wrappers.
        var strippedLeading = true
        while strippedLeading {
            strippedLeading = false
            if title.hasPrefix("#") {
                title = String(title.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                strippedLeading = true
            } else {
                for bullet in ["- ", "* ", "• "] where title.hasPrefix(bullet) {
                    title = String(title.dropFirst(bullet.count)).trimmingCharacters(in: .whitespaces)
                    strippedLeading = true
                    break
                }
            }
        }
        // Strip leading "Title:" / "Topic:" prefixes and surrounding Markdown emphasis/code or quotes repeatedly.
        let wrappers: [(String, String)] = [
            ("**", "**"), ("__", "__"), ("*", "*"), ("_", "_"), ("`", "`"),
            ("\"", "\""), ("'", "'"), ("“", "”"), ("‘", "’")
        ]
        var stripped = true
        while stripped {
            stripped = false
            let lowered = title.lowercased()
            for prefix in ["title:", "topic:", "subject:", "heading:"] where lowered.hasPrefix(prefix) {
                title = String(title.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                stripped = true
                break
            }
            for (open, close) in wrappers where title.hasPrefix(open) && title.hasSuffix(close) && title.count > open.count + close.count {
                title = String(title.dropFirst(open.count).dropLast(close.count)).trimmingCharacters(in: .whitespaces)
                stripped = true
            }
        }
        // Collapse internal whitespace and trim trailing sentence-ending punctuation that doesn't belong in a title.
        title = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while let last = title.last, [".", ":", ";"].contains(last) {
            title.removeLast()
        }
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        if title.count > maxLength {
            let prefix = String(title.prefix(maxLength))
            if let cut = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: cut) > maxLength / 2 {
                title = String(prefix[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                title = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return title.isEmpty ? nil : title
    }
}

/// Decides whether a recording that just finished transcribing should be automatically given a topic title.
/// Never bulk-titles historical or imported recordings, and never overwrites a user-entered (or user-cleared) title.
public enum AutoTitlePolicy {
    public static func shouldAutoTitle(
        manifest: RecordingManifest,
        transcript: Transcript,
        enabled: Bool,
        enabledSince: Date
    ) -> Bool {
        guard enabled, manifest.isLive, manifest.origin == nil, !transcript.isImported,
              manifest.createdAt >= enabledSince,
              manifest.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
              manifest.titleModifiedAt == nil else { return false }
        return !SummaryInput.lines(of: transcript).isEmpty
    }
}

/// Formats a recording's summary (and optional speaker-fixed transcript) as clean Markdown for clipboard/notes export.
public enum SummaryMarkdown {
    public static func format(
        title: String,
        createdAt: Date,
        deviceName: String? = nil,
        summaryTitle: String,
        summaryText: String,
        summaryMeta: String? = nil,
        transcript: Transcript? = nil,
        engineDisplayName: String? = nil,
        includeTranscript: Bool = true
    ) -> String {
        var lines: [String] = []
        let heading = title.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append("# \(heading.isEmpty ? "Afterword Recording" : heading)")
        lines.append("")

        let formattedDate = createdAt.formatted(date: .abbreviated, time: .shortened)
        if let deviceName, !deviceName.isEmpty {
            lines.append("- **Recorded:** \(formattedDate) · \(deviceName)")
        } else {
            lines.append("- **Recorded:** \(formattedDate)")
        }
        if let transcript {
            let engineLabel = engineDisplayName ?? transcript.engine
            let modelPart = transcript.model.flatMap { $0.isEmpty ? nil : " (`\($0)`)" } ?? ""
            lines.append("- **Engine:** \(engineLabel)\(modelPart) · `\(transcript.localeIdentifier)`")
            if !transcript.orderedSpeakers.isEmpty {
                let names = transcript.orderedSpeakers.map { transcript.displaySpeakerName(for: $0) }.joined(separator: ", ")
                lines.append("- **Speakers:** \(names)")
            }
        }

        let sectionHeading = summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append("")
        lines.append("## \(sectionHeading.isEmpty ? "Summary" : sectionHeading)")
        if let meta = summaryMeta?.trimmingCharacters(in: .whitespacesAndNewlines), !meta.isEmpty {
            lines.append("")
            lines.append("_\(meta)_")
        }
        lines.append("")
        lines.append(summaryText.trimmingCharacters(in: .whitespacesAndNewlines))

        if includeTranscript, let transcript, !transcript.segments.isEmpty {
            lines.append("")
            lines.append("---")
            lines.append("")
            lines.append("## Transcript")
            lines.append("")
            for segment in transcript.segments {
                let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if let label = transcript.speaker(of: segment) {
                    let speaker = transcript.displaySpeakerName(for: label)
                    lines.append("- **`\(segment.formattedStartTimestamp)`** **\(speaker):** \(trimmed)")
                } else {
                    lines.append("- **`\(segment.formattedStartTimestamp)`** \(trimmed)")
                }
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }
}
