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

    public private(set) var schemaVersion: Int
    public private(set) var recordingId: UUID
    public private(set) var engine: String
    public private(set) var model: String?
    public private(set) var localeIdentifier: String
    public private(set) var completedAt: Date
    public private(set) var segments: [TranscriptSegment]
    /// Optional user-assigned custom display names keyed by raw speaker label (e.g., `"Speaker 1": "Alex"`).
    public private(set) var speakerNames: [String: String]?
    /// When each speaker's name was last set or reset, keyed by raw speaker label. A reset keeps its timestamp
    /// (with no name), so merging with an older copy can't bring the old name back.
    public private(set) var speakerNamesModifiedAt: [String: Date]?
    /// Set for transcripts imported from another app (MacWhisper, Just Press Record). Optional and ignored by
    /// older builds.
    public private(set) var provenance: TranscriptProvenance?
    /// The user's speaker fix-ups (segments moved to another speaker, speakers merged), kept beside the diarized
    /// labels instead of rewriting them. Optional; an older build drops it when it re-saves the transcript.
    public private(set) var speakerFixups: SpeakerFixups?

    /// Set when each channel of a recorded call was transcribed on its own, which tells who spoke. Nil for a call's live
    /// preview, made from both channels mixed. Optional; an older build drops it when it re-saves the transcript.
    public private(set) var audioLayout: RecordingAudioLayout?
    /// True for the transcript a Mac made while recording: a stand-in until the whole recording is transcribed, since the
    /// live speech detector can skip quiet words. Nil for any other. Optional; an older build drops it when it re-saves
    /// the transcript.
    public private(set) var isLivePreview: Bool?

    /// The label of the person recording: their own channel of a call, and "this was me" fix-ups.
    public static let meSpeakerLabel = "Me"
    /// The label of a call's other side, while its speakers aren't told apart.
    public static let othersSpeakerLabel = "Others"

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
        provenance: TranscriptProvenance? = nil,
        speakerFixups: SpeakerFixups? = nil,
        audioLayout: RecordingAudioLayout? = nil,
        isLivePreview: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.audioLayout = audioLayout
        self.isLivePreview = isLivePreview == true ? true : nil
        self.provenance = provenance
        self.speakerFixups = speakerFixups?.isEmpty == false ? speakerFixups : nil
        self.recordingId = recordingId
        self.engine = engine
        self.model = model
        self.localeIdentifier = localeIdentifier
        self.completedAt = completedAt
        self.segments = Self.numbered(segments)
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

    /// Unique speaker labels, after fix-ups, ordered deterministically by first appearance in the transcript.
    public var orderedSpeakers: [String] {
        var seen: Set<String> = []
        var ordered: [String] = []
        for segment in segments {
            guard let label = speaker(of: segment) else { continue }
            if seen.insert(label).inserted {
                ordered.append(label)
            }
        }
        return ordered
    }

    /// The segment's speaker label after the user's fix-ups (a reassignment, then any merges), or nil when it has
    /// none. Names are looked up by this label (`displaySpeakerName(for:)`).
    public func speaker(of segment: TranscriptSegment) -> String? {
        let raw = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
        let assigned = speakerFixups?.segments?[String(segment.index)]?.speaker ?? raw
        guard let assigned, !assigned.isEmpty else { return nil }
        return resolvingMerges(assigned)
    }

    /// True when the user moved this segment to another speaker.
    public func isReassigned(_ segment: TranscriptSegment) -> Bool {
        speakerFixups?.segments?[String(segment.index)]?.speaker != nil
    }

    /// Follows merges from `label` to the speaker it now belongs to. Two devices can merge A into B and B into A at
    /// once; a loop like that resolves to the first of its labels in sort order, so they become one speaker.
    private func resolvingMerges(_ label: String) -> String {
        var path = [label]
        while let next = speakerFixups?.merges?[path[path.count - 1]]?.speaker, !next.isEmpty {
            if let loop = path.firstIndex(of: next) { return path[loop...].min() ?? next }
            path.append(next)
        }
        return path[path.count - 1]
    }

    /// Moves one segment to `speaker` (an existing label or `meSpeakerLabel`), or back to its diarized speaker with
    /// nil. Bumps `completedAt` like a rename, so the newest edit wins across devices.
    public func reassigningSegment(_ index: Int, to speaker: String?, updatedAt: Date = Date()) -> Transcript {
        guard segments.indices.contains(index) else { return self }
        let target = speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = segments[index].speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isReset = target == nil || target?.isEmpty == true || target == raw
        let current = speakerFixups?.segments?[String(index)]
        if isReset && current?.speaker == nil { return self }
        let nextTimestamp = max(updatedAt, completedAt.addingTimeInterval(0.001))
        var fixups = speakerFixups ?? SpeakerFixups()
        fixups.segments = (fixups.segments ?? [:]).merging(
            [String(index): SpeakerFixup(speaker: isReset ? nil : target, modifiedAt: nextTimestamp)]
        ) { $1 }
        return withSpeakerFixups(fixups, completedAt: nextTimestamp)
    }

    /// Merges every segment of `source` into `target` (both as `orderedSpeakers` lists them). Merging into a speaker
    /// that is already merged into `source` is ignored, so merges never loop.
    public func mergingSpeaker(_ source: String, into target: String, updatedAt: Date = Date()) -> Transcript {
        let from = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let into = resolvingMerges(target.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !from.isEmpty, !into.isEmpty, from != into else { return self }
        let nextTimestamp = max(updatedAt, completedAt.addingTimeInterval(0.001))
        var fixups = speakerFixups ?? SpeakerFixups()
        fixups.merges = (fixups.merges ?? [:]).merging([from: SpeakerFixup(speaker: into, modifiedAt: nextTimestamp)]) { $1 }
        return withSpeakerFixups(fixups, completedAt: nextTimestamp)
    }

    /// Undoes every merge into `target`, so the speakers merged into it come back.
    public func unmergingSpeakers(into target: String, updatedAt: Date = Date()) -> Transcript {
        let into = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let merged = mergedSpeakers(into: into)
        guard !merged.isEmpty else { return self }
        let nextTimestamp = max(updatedAt, completedAt.addingTimeInterval(0.001))
        var fixups = speakerFixups ?? SpeakerFixups()
        for label in merged {
            fixups.merges?[label] = SpeakerFixup(speaker: nil, modifiedAt: nextTimestamp)
        }
        return withSpeakerFixups(fixups, completedAt: nextTimestamp)
    }

    /// The labels merged straight into `target`.
    public func mergedSpeakers(into target: String) -> [String] {
        (speakerFixups?.merges ?? [:]).filter { $0.value.speaker == target }.keys.sorted()
    }

    public func renamingSpeaker(_ rawSpeaker: String, to newName: String?, updatedAt: Date = Date()) -> Transcript {
        let key = rawSpeaker.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return self }
        var updated = speakerNames ?? [:]
        var times = speakerNamesModifiedAt ?? [:]
        let cleaned = newName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleaned.isEmpty || cleaned == key {
            updated.removeValue(forKey: key)
        } else {
            updated[key] = cleaned
            // Naming someone Me replaces any automatic Me on another speaker so two speakers never become Me.
            if SpeakerNameMemory.normalized(cleaned) == Self.meSpeakerLabel {
                for otherKey in Array(times.keys) where otherKey != key && times[otherKey] == Self.automaticNameTime {
                    updated.removeValue(forKey: otherKey)
                    times.removeValue(forKey: otherKey)
                }
            }
        }
        let nextTimestamp = max(updatedAt, completedAt.addingTimeInterval(0.001))
        times[key] = nextTimestamp
        return withSpeakerNames(updated, times, completedAt: nextTimestamp)
    }

    // MARK: - Me, by voice

    /// The time on a name the voiceprint gave. Older than any edit, so what the user calls a speaker, or resets, wins on
    /// every device, whichever was saved first.
    private static let automaticNameTime = Date(timeIntervalSince1970: 0)

    /// True when the voiceprint called this speaker Me and nobody has changed it.
    public func isAutomaticName(of rawSpeaker: String) -> Bool {
        speakerNamesModifiedAt?[rawSpeaker] == Self.automaticNameTime
    }

    /// Whether the user has named, reset, moved or merged a speaker here.
    public var hasEditedSpeakers: Bool {
        speakerFixups != nil || Set((speakerNames ?? [:]).keys).union((speakerNamesModifiedAt ?? [:]).keys).contains { !isAutomaticName(of: $0) }
    }

    /// Calls `speaker` Me, because their voice is the owner's. It is an ordinary name that can be changed or reset. Nothing
    /// changes in a call, whose channels tell who is Me, or where the user has already said who this speaker is, who Me
    /// is, or who said what.
    public func taggingMe(_ speaker: String?) -> Transcript {
        let speakers = orderedSpeakers
        guard let speaker, audioLayout == nil, speakerFixups == nil, speakers.contains(speaker),
              speakerNames?[speaker] == nil, speakerNamesModifiedAt?[speaker] == nil,
              !speakers.contains(where: { SpeakerNameMemory.normalized(displaySpeakerName(for: $0)) == Self.meSpeakerLabel }) else {
            return self
        }
        return withSpeakerNames(
            (speakerNames ?? [:]).merging([speaker: Self.meSpeakerLabel]) { $1 },
            (speakerNamesModifiedAt ?? [:]).merging([speaker: Self.automaticNameTime]) { $1 },
            completedAt: completedAt
        )
    }

    /// Keeps only names (and their timestamps) for speakers that still appear, e.g. after re-diarization.
    public func keepingSpeakerNames(for presentSpeakers: Set<String>) -> Transcript {
        let names = (speakerNames ?? [:]).filter { presentSpeakers.contains($0.key) }
        let times = (speakerNamesModifiedAt ?? [:]).filter { presentSpeakers.contains($0.key) }
        guard names.count != (speakerNames?.count ?? 0) || times.count != (speakerNamesModifiedAt?.count ?? 0) else {
            return self
        }
        return withSpeakerNames(names, times, completedAt: completedAt)
    }

    /// True when both transcripts have the same segments (times, text, and raw speaker labels), so raw labels
    /// refer to the same voices.
    public func hasSameTimeline(as other: Transcript) -> Bool {
        segments.count == other.segments.count
            && zip(segments, other.segments).allSatisfy {
                $0.startMs == $1.startMs && $0.endMs == $1.endMs && $0.text == $1.text && $0.speaker == $1.speaker
            }
    }

    /// Merges speaker names per speaker, and fix-ups per segment and per merged speaker, with `other` (same
    /// timeline only): whichever side set or reset one more recently wins, including resets. Names without
    /// timestamps on either side (older data) only fill gaps. Everything else about `self` is kept.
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
            let ownName = ownNames[key]
            let otherName = otherNames[key]
            let ownTime = ownTimes[key]
            let otherTime = otherTimes[key]
            let ownAuto = ownTime == Self.automaticNameTime
            let otherAuto = otherTime == Self.automaticNameTime
            let ownHumanTime = ownAuto ? nil : ownTime
            let otherHumanTime = otherAuto ? nil : otherTime

            if ownHumanTime != nil || otherHumanTime != nil {
                // Any real user edit or reset wins over legacy names, automatic names, and absent entries.
                if (otherHumanTime ?? .distantPast) > (ownHumanTime ?? .distantPast) {
                    if let otherName { names[key] = otherName }
                    times[key] = otherHumanTime
                } else {
                    if let ownName { names[key] = ownName }
                    times[key] = ownHumanTime
                }
            } else if (!ownAuto && ownName != nil) || (!otherAuto && otherName != nil) {
                // Legacy user names (no timestamp) beat automatic names and fill gaps.
                if let name = (!ownAuto ? ownName : nil) ?? (!otherAuto ? otherName : nil) {
                    names[key] = name
                }
            } else if ownAuto && otherAuto {
                if let name = ownName ?? otherName { names[key] = name }
                times[key] = Self.automaticNameTime
            } else if ownAuto || otherAuto {
                // Automatic name vs absent: a strictly newer re-identification that dropped the automatic label wins,
                // while an automatic label on the same or newer transcript still fills an untouched gap.
                let keepOwn = ownAuto && completedAt >= other.completedAt
                let keepOther = otherAuto && other.completedAt >= completedAt
                if keepOwn, let ownName {
                    names[key] = ownName
                    times[key] = Self.automaticNameTime
                } else if keepOther, let otherName {
                    names[key] = otherName
                    times[key] = Self.automaticNameTime
                }
            }
        }
        // If a user explicitly named any speaker Me, drop any automatic Me so two speakers never become Me.
        let hasUserMe = names.contains { key, value in
            times[key] != Self.automaticNameTime && SpeakerNameMemory.normalized(value) == Self.meSpeakerLabel
        }
        if hasUserMe {
            for key in Array(times.keys) where times[key] == Self.automaticNameTime {
                names.removeValue(forKey: key)
                times.removeValue(forKey: key)
            }
        } else {
            let autoMeKeys = times.keys.filter { times[$0] == Self.automaticNameTime }.sorted()
            if autoMeKeys.count > 1 {
                // Disambiguate if two devices auto-tagged different speakers on the same timeline.
                let keep: String? = if completedAt > other.completedAt {
                    autoMeKeys.first { ownTimes[$0] == Self.automaticNameTime }
                } else if other.completedAt > completedAt {
                    autoMeKeys.first { otherTimes[$0] == Self.automaticNameTime }
                } else {
                    autoMeKeys.first
                }
                for key in autoMeKeys where key != keep {
                    names.removeValue(forKey: key)
                    times.removeValue(forKey: key)
                }
            }
        }
        let fixups = SpeakerFixups.merging(speakerFixups, other.speakerFixups)
        guard names != ownNames || times != ownTimes || fixups != speakerFixups else { return self }
        var merged = withSpeakerNames(names, times, completedAt: completedAt)
        merged.speakerFixups = fixups
        return merged
    }

    /// New segments (re-diarization): fix-ups made against the old labels and segments no longer apply, nor does the
    /// voiceprint's choice among the old speakers.
    public func withSegments(_ newSegments: [TranscriptSegment], updatedAt: Date = Date()) -> Transcript {
        var copy = withSpeakerNames(
            (speakerNames ?? [:]).filter { !isAutomaticName(of: $0.key) },
            (speakerNamesModifiedAt ?? [:]).filter { !isAutomaticName(of: $0.key) },
            completedAt: completedAt
        )
        copy.segments = Self.numbered(newSegments)
        copy.speakerFixups = nil
        copy.completedAt = max(updatedAt, completedAt.addingTimeInterval(0.001))
        return copy
    }

    private func withSpeakerFixups(_ fixups: SpeakerFixups, completedAt: Date) -> Transcript {
        var copy = self
        copy.speakerFixups = fixups.isEmpty ? nil : fixups
        copy.completedAt = completedAt
        return copy
    }

    private func withSpeakerNames(_ names: [String: String], _ times: [String: Date], completedAt: Date) -> Transcript {
        var copy = self
        copy.speakerNames = names.isEmpty ? nil : names
        copy.speakerNamesModifiedAt = times.isEmpty ? nil : times
        copy.completedAt = completedAt
        return copy
    }

    private static func numbered(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        segments.enumerated().map { index, segment in
            TranscriptSegment(
                index: index, startMs: segment.startMs, endMs: segment.endMs, text: segment.text, speaker: segment.speaker
            )
        }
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
                if let speaker = speaker(of: segment) {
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
            let line = if let speaker = speaker(of: segment) {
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
            let line = if let speaker = speaker(of: segment) {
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
            if let label = speaker(of: segment) {
                let speaker = displaySpeakerName(for: label)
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
            let label = speaker(of: segment)
            let resolved = label.map { displaySpeakerName(for: $0) }
            return ExportedJSONDocument.ExportedSegment(
                index: segment.index,
                startMs: segment.startMs,
                endMs: segment.endMs,
                timestamp: segment.formattedStartTimestamp,
                speakerId: label,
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

    /// The start of `plainText` on one line, at most `limit` characters, without joining the rest of it.
    public func excerpt(_ limit: Int) -> String {
        var out = ""
        for segment in segments {
            if out.count >= limit { break }
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if !out.isEmpty { out += " " }
            out += text.replacingOccurrences(of: "\n", with: " ")
        }
        return String(out.prefix(limit))
    }
}

/// One fix-up: the speaker a segment (or a merged speaker) now belongs to, or nil once undone. An undo keeps its
/// time, so merging with an older copy can't bring the fix-up back.
public struct SpeakerFixup: Codable, Sendable, Equatable, Hashable {
    public let speaker: String?
    public let modifiedAt: Date

    public init(speaker: String?, modifiedAt: Date) {
        self.speaker = speaker
        self.modifiedAt = modifiedAt
    }
}

/// The user's speaker fix-ups for one transcript, stored beside `speakerNames` in its JSON. The diarized labels in
/// `segments` are never rewritten, so the raw transcript and the multi-engine comparison stay as transcribed.
public struct SpeakerFixups: Codable, Sendable, Equatable, Hashable {
    /// Segment index (as a string) → its speaker.
    public var segments: [String: SpeakerFixup]?
    /// Speaker label → the speaker it was merged into.
    public var merges: [String: SpeakerFixup]?

    public init(segments: [String: SpeakerFixup]? = nil, merges: [String: SpeakerFixup]? = nil) {
        self.segments = segments
        self.merges = merges
    }

    var isEmpty: Bool { (segments ?? [:]).isEmpty && (merges ?? [:]).isEmpty }

    /// Per key, the more recent side wins (ties keep `own`).
    static func merging(_ own: SpeakerFixups?, _ other: SpeakerFixups?) -> SpeakerFixups? {
        func merge(_ lhs: [String: SpeakerFixup]?, _ rhs: [String: SpeakerFixup]?) -> [String: SpeakerFixup]? {
            let merged = (lhs ?? [:]).merging(rhs ?? [:]) { mine, theirs in theirs.modifiedAt > mine.modifiedAt ? theirs : mine }
            return merged.isEmpty ? nil : merged
        }
        let result = SpeakerFixups(segments: merge(own?.segments, other?.segments), merges: merge(own?.merges, other?.merges))
        return result.isEmpty ? nil : result
    }
}
