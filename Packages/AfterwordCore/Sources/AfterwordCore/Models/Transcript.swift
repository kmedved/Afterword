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
    /// Optional user-assigned custom display names keyed by raw speaker label (e.g., `"Speaker 1": "Alex"`).
    public let speakerNames: [String: String]?
    /// When each speaker's name was last set or reset, keyed by raw speaker label. A reset keeps its timestamp
    /// (with no name), so merging with an older copy can't bring the old name back.
    public let speakerNamesModifiedAt: [String: Date]?
    /// Set for transcripts imported from another app (MacWhisper, Just Press Record). Optional and ignored by
    /// older builds.
    public let provenance: TranscriptProvenance?

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        recordingId: UUID,
        engine: String,
        model: String? = nil,
        localeIdentifier: String,
        completedAt: Date,
        segments: [TranscriptSegment],
        speakerNames: [String: String]? = nil,
        speakerNamesModifiedAt: [String: Date]? = nil,
        provenance: TranscriptProvenance? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.provenance = provenance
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
        let cleaned = speakerNames?.reduce(into: [String: String]()) { acc, pair in
            let key = pair.key.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = pair.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty && !value.isEmpty {
                acc[key] = value
            }
        }
        self.speakerNames = (cleaned?.isEmpty == false) ? cleaned : nil
        let cleanedTimes = speakerNamesModifiedAt?.reduce(into: [String: Date]()) { acc, pair in
            let key = pair.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                acc[key] = pair.value
            }
        }
        self.speakerNamesModifiedAt = (cleanedTimes?.isEmpty == false) ? cleanedTimes : nil
    }

    public func displaySpeakerName(for rawSpeaker: String) -> String {
        let trimmedKey = rawSpeaker.trimmingCharacters(in: .whitespacesAndNewlines)
        if let custom = speakerNames?[trimmedKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return trimmedKey
    }

    /// Unique raw speaker labels ordered deterministically by first appearance in the transcript.
    public var orderedSpeakers: [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for segment in segments {
            guard let raw = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                continue
            }
            if seen.insert(raw).inserted {
                ordered.append(raw)
            }
        }
        return ordered
    }

    public func speakerOrdinal(for rawSpeaker: String) -> Int {
        let trimmed = rawSpeaker.trimmingCharacters(in: .whitespacesAndNewlines)
        return orderedSpeakers.firstIndex(of: trimmed) ?? 0
    }

    public func renamingSpeaker(_ rawSpeaker: String, to newName: String?, updatedAt: Date = Date()) -> Transcript {
        let key = rawSpeaker.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return self }
        var updated = speakerNames ?? [:]
        let cleaned = newName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleaned.isEmpty || cleaned == key {
            updated.removeValue(forKey: key)
        } else {
            updated[key] = cleaned
        }
        let nextTimestamp = max(updatedAt, completedAt.addingTimeInterval(0.001))
        var times = speakerNamesModifiedAt ?? [:]
        times[key] = nextTimestamp
        return Transcript(
            schemaVersion: schemaVersion,
            recordingId: recordingId,
            engine: engine,
            model: model,
            localeIdentifier: localeIdentifier,
            completedAt: nextTimestamp,
            segments: segments,
            speakerNames: updated.isEmpty ? nil : updated,
            speakerNamesModifiedAt: times,
            provenance: provenance
        )
    }

    /// Keeps only names (and their timestamps) for speakers that still appear, e.g. after re-diarization.
    public func keepingSpeakerNames(for presentSpeakers: Set<String>) -> Transcript {
        let names = (speakerNames ?? [:]).filter { presentSpeakers.contains($0.key) }
        let times = (speakerNamesModifiedAt ?? [:]).filter { presentSpeakers.contains($0.key) }
        guard names.count != (speakerNames?.count ?? 0) || times.count != (speakerNamesModifiedAt?.count ?? 0) else {
            return self
        }
        return Transcript(
            schemaVersion: schemaVersion,
            recordingId: recordingId,
            engine: engine,
            model: model,
            localeIdentifier: localeIdentifier,
            completedAt: completedAt,
            segments: segments,
            speakerNames: names,
            speakerNamesModifiedAt: times,
            provenance: provenance
        )
    }

    /// True when both transcripts have the same segments (times, text, and raw speaker labels), so raw labels
    /// refer to the same voices.
    public func hasSameTimeline(as other: Transcript) -> Bool {
        segments.count == other.segments.count
            && zip(segments, other.segments).allSatisfy {
                $0.startMs == $1.startMs && $0.endMs == $1.endMs && $0.text == $1.text && $0.speaker == $1.speaker
            }
    }

    /// Merges speaker names per speaker with `other` (same timeline only): whichever side set or reset a
    /// speaker's name more recently wins, including resets. Names without timestamps on either side (older
    /// data) only fill gaps. Everything else about `self` is kept.
    public func mergingSpeakerNames(from other: Transcript) -> Transcript {
        guard hasSameTimeline(as: other) else { return self }
        let ownNames = speakerNames ?? [:]
        let otherNames = other.speakerNames ?? [:]
        let ownTimes = speakerNamesModifiedAt ?? [:]
        let otherTimes = other.speakerNamesModifiedAt ?? [:]
        let keys = Set(ownNames.keys).union(otherNames.keys).union(ownTimes.keys).union(otherTimes.keys)

        var names: [String: String] = [:]
        var times: [String: Date] = [:]
        for key in keys {
            let ownTime = ownTimes[key]
            let otherTime = otherTimes[key]
            if ownTime == nil && otherTime == nil {
                if let name = ownNames[key] ?? otherNames[key] { names[key] = name }
            } else if (otherTime ?? .distantPast) > (ownTime ?? .distantPast) {
                if let name = otherNames[key] { names[key] = name }
                times[key] = otherTime
            } else {
                if let name = ownNames[key] { names[key] = name }
                times[key] = ownTime
            }
        }
        guard names != ownNames || times != ownTimes else { return self }
        return Transcript(
            schemaVersion: schemaVersion,
            recordingId: recordingId,
            engine: engine,
            model: model,
            localeIdentifier: localeIdentifier,
            completedAt: completedAt,
            segments: segments,
            speakerNames: names,
            speakerNamesModifiedAt: times,
            provenance: provenance
        )
    }

    public func withSegments(_ newSegments: [TranscriptSegment], updatedAt: Date = Date()) -> Transcript {
        let nextTimestamp = max(updatedAt, completedAt.addingTimeInterval(0.001))
        return Transcript(
            schemaVersion: schemaVersion,
            recordingId: recordingId,
            engine: engine,
            model: model,
            localeIdentifier: localeIdentifier,
            completedAt: nextTimestamp,
            segments: newSegments,
            speakerNames: speakerNames,
            speakerNamesModifiedAt: speakerNamesModifiedAt,
            provenance: provenance
        )
    }

    /// True for transcripts imported from another app (`imported.*` engine IDs).
    public var isImported: Bool {
        ImportedTranscriptEngine.isImported(engine)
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
                    let display = displaySpeakerName(for: speaker)
                    return "[\(segment.formattedStartTimestamp)] \(display): \(trimmed)"
                }
                return "[\(segment.formattedStartTimestamp)] \(trimmed)"
            }
            .joined(separator: "\n")
    }

    /// SubRip: cues numbered 1, 2, 3… with no gaps, each followed by a blank line.
    public var srtText: String {
        var cues: [String] = []
        for segment in segments {
            let body = Self.subtitleSafeText(segment.text)
                .replacingOccurrences(of: "-->", with: "->")
            guard !body.isEmpty else { continue }
            let start = Self.formatSubtitleTimestamp(milliseconds: segment.startMs, decimalSeparator: ",")
            let end = Self.formatSubtitleTimestamp(milliseconds: max(segment.endMs, segment.startMs + 100), decimalSeparator: ",")
            let line = if let speaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
                "[\(Self.srtSafeSpeakerName(displaySpeakerName(for: speaker)))]: \(body)"
            } else {
                body
            }
            cues.append("\(cues.count + 1)\n\(start) --> \(end)\n\(line)")
        }
        return cues.isEmpty ? "" : cues.joined(separator: "\n\n") + "\n"
    }

    public var vttText: String {
        let cues = segments.compactMap { segment -> String? in
            let body = Self.escapeWebVTT(Self.subtitleSafeText(segment.text))
            guard !body.isEmpty else { return nil }
            let start = Self.formatSubtitleTimestamp(milliseconds: segment.startMs, decimalSeparator: ".")
            let end = Self.formatSubtitleTimestamp(milliseconds: max(segment.endMs, segment.startMs + 100), decimalSeparator: ".")
            let line = if let speaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !speaker.isEmpty {
                "<v \(Self.escapeWebVTT(Self.subtitleSafeText(displaySpeakerName(for: speaker))))>\(body)</v>"
            } else {
                body
            }
            return "\(start) --> \(end)\n\(line)"
        }
        .joined(separator: "\n\n")
        return cues.isEmpty ? "WEBVTT\n" : "WEBVTT\n\n\(cues)\n"
    }

    /// Trims each line and drops empty ones: a blank line inside a cue would end the cue early.
    static func subtitleSafeText(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// WebVTT cue text treats `<` as a tag and `&` as an entity; escaping `>` also neutralizes `-->`.
    static func escapeWebVTT(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Keeps the `[Name]: text` speaker prefix parseable.
    static func srtSafeSpeakerName(_ name: String) -> String {
        subtitleSafeText(name)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "[", with: "(")
            .replacingOccurrences(of: "]", with: ")")
    }

    /// Formats the transcript as clean Markdown (ready for Obsidian, Notion, Apple Notes, or LLMs).
    public func markdownText(
        title: String,
        createdAt: Date? = nil,
        deviceName: String? = nil,
        engineDisplayName: String? = nil
    ) -> String {
        var lines: [String] = []
        let heading = title.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append("# \(heading.isEmpty ? "Afterword Transcript" : heading)")
        lines.append("")

        if let createdAt {
            let formattedDate = createdAt.formatted(date: .abbreviated, time: .shortened)
            if let deviceName, !deviceName.isEmpty {
                lines.append("- **Recorded:** \(formattedDate) · \(deviceName)")
            } else {
                lines.append("- **Recorded:** \(formattedDate)")
            }
        }
        let engineLabel = engineDisplayName ?? engine
        let modelPart = model.flatMap { $0.isEmpty ? nil : " (`\($0)`)" } ?? ""
        lines.append("- **Engine:** \(engineLabel)\(modelPart) · `\(localeIdentifier)`")
        if !orderedSpeakers.isEmpty {
            let names = orderedSpeakers.map { displaySpeakerName(for: $0) }.joined(separator: ", ")
            lines.append("- **Speakers:** \(names)")
        }
        lines.append("")
        lines.append("---")
        lines.append("")

        for segment in segments {
            let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let rawSpeaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSpeaker.isEmpty {
                let speaker = displaySpeakerName(for: rawSpeaker)
                lines.append("- **`\(segment.formattedStartTimestamp)`** **\(speaker):** \(trimmed)")
            } else {
                lines.append("- **`\(segment.formattedStartTimestamp)`** \(trimmed)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Versioned structured JSON export document for scripts, automation, and LLM pipelines.
    public struct ExportedJSONDocument: Codable, Sendable, Equatable {
        public struct ExportedSegment: Codable, Sendable, Equatable {
            public let index: Int
            public let startMs: Int
            public let endMs: Int
            public let timestamp: String
            public let speakerId: String?
            public let speaker: String?
            public let text: String
        }

        public let schemaVersion: Int
        public let recordingId: UUID
        public let title: String?
        public let recordedAt: Date?
        public let sourceDevice: String?
        public let engine: String
        public let engineDisplayName: String?
        public let model: String?
        public let localeIdentifier: String
        public let completedAt: Date
        public let speakers: [String: String]
        public let plainText: String
        public let segments: [ExportedSegment]
    }

    public func exportedJSON(
        title: String? = nil,
        createdAt: Date? = nil,
        deviceName: String? = nil,
        engineDisplayName: String? = nil
    ) throws -> String {
        var resolvedSpeakers: [String: String] = [:]
        for raw in orderedSpeakers {
            resolvedSpeakers[raw] = displaySpeakerName(for: raw)
        }
        let exportedSegments = segments.map { segment in
            let raw = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolved = raw.flatMap { $0.isEmpty ? nil : displaySpeakerName(for: $0) }
            return ExportedJSONDocument.ExportedSegment(
                index: segment.index,
                startMs: segment.startMs,
                endMs: segment.endMs,
                timestamp: segment.formattedStartTimestamp,
                speakerId: raw?.isEmpty == true ? nil : raw,
                speaker: resolved,
                text: segment.text
            )
        }
        let document = ExportedJSONDocument(
            schemaVersion: Self.currentSchemaVersion,
            recordingId: recordingId,
            title: title,
            recordedAt: createdAt,
            sourceDevice: deviceName,
            engine: engine,
            engineDisplayName: engineDisplayName,
            model: model,
            localeIdentifier: localeIdentifier,
            completedAt: completedAt,
            speakers: resolvedSpeakers,
            plainText: plainText,
            segments: exportedSegments
        )
        let data = try AfterwordJSONCoding.makeEncoder().encode(document)
        return String(decoding: data, as: UTF8.self) + "\n"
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
            if segment.text.localizedCaseInsensitiveContains(needle) {
                return true
            }
            if let raw = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw.localizedCaseInsensitiveContains(needle)
                    || displaySpeakerName(for: raw).localizedCaseInsensitiveContains(needle)
            }
            return false
        }
    }
}
