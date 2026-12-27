import Foundation

/// Filtering helpers for speaker labels when building cross-recording autocomplete history.
public enum SpeakerNameMemory {
    /// Returns true for empty strings or generic diarizer labels (`"Speaker 1"`, `"SPEAKER_00"`, `"Unknown"`, etc.)
    /// that should never be stored in cross-recording speaker name history.
    /// Keeps `"Me"` and real names.
    public static func isGenericSpeakerLabel(_ raw: String) -> Bool {
        let cleaned = normalized(raw)
        guard !cleaned.isEmpty else { return true }
        let lower = cleaned.lowercased()
        if ["speaker", "unknown", "unknown speaker", "unassigned", Transcript.othersSpeakerLabel.lowercased()].contains(lower) {
            return true
        }
        // Generic numbered diarization labels: "Speaker 1", "Speaker 2", "SPEAKER_00", "Speaker-3", "Speaker1".
        if lower.hasPrefix("speaker") {
            let remainder = lower.dropFirst("speaker".count)
            let stripped = remainder.drop { $0 == " " || $0 == "_" || $0 == "-" || $0 == "#" }
            if !stripped.isEmpty, stripped.allSatisfy(\.isNumber) {
                return true
            }
        }
        return false
    }

    /// Trims whitespace, collapses internal whitespace, and canonicalizes `"me"` (any case) to `"Me"`.
    public static func normalized(_ raw: String) -> String {
        let collapsed = raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if collapsed.caseInsensitiveCompare(Transcript.meSpeakerLabel) == .orderedSame {
            return Transcript.meSpeakerLabel
        }
        return collapsed
    }
}

/// Cross-recording recency history of speaker names entered by the user (`speakerNames` and `speakerFixups`).
/// Excludes generic `"Speaker 1"`/`"Speaker 2"` labels, keeps `"Me"` and real names in recency order,
/// and absorbs synced live transcripts from other devices so autocomplete stays consistent across Mac and iPhone.
public struct SpeakerNameHistory: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable, Hashable {
        public let name: String
        public let lastUsedAt: Date

        public init(name: String, lastUsedAt: Date) {
            self.name = name
            self.lastUsedAt = lastUsedAt
        }
    }

    public static let currentSchemaVersion = 1
    public static let defaultMaxEntries = 50

    public private(set) var schemaVersion: Int
    public private(set) var entries: [Entry]

    public init(schemaVersion: Int = Self.currentSchemaVersion, entries: [Entry] = []) {
        self.schemaVersion = schemaVersion
        self.entries = []
        for entry in entries {
            record(entry.name, at: entry.lastUsedAt)
        }
    }

    /// Records a single speaker name in recency order. Returns true when history changed.
    @discardableResult
    public mutating func record(_ rawName: String, at date: Date = Date(), maxEntries: Int = defaultMaxEntries) -> Bool {
        let name = SpeakerNameMemory.normalized(rawName)
        guard !SpeakerNameMemory.isGenericSpeakerLabel(name) else { return false }

        let roundedDate = AfterwordJSONCoding.millisecondRounded(date)
        let before = entries
        if let existingIndex = entries.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            let existing = entries[existingIndex]
            if roundedDate >= existing.lastUsedAt {
                entries[existingIndex] = Entry(name: name, lastUsedAt: roundedDate)
            }
        } else {
            entries.append(Entry(name: name, lastUsedAt: roundedDate))
        }
        sortAndTrim(maxEntries: maxEntries)
        return entries != before
    }

    /// Extracts remembered names from one transcript's `speakerNames` and `speakerFixups` (reassignments and merges).
    @discardableResult
    public mutating func record(from transcript: Transcript, maxEntries: Int = defaultMaxEntries) -> Bool {
        var changed = false
        if let names = transcript.speakerNames {
            for (raw, custom) in names {
                let at = transcript.speakerNamesModifiedAt?[raw] ?? transcript.completedAt
                if record(custom, at: at, maxEntries: maxEntries) { changed = true }
            }
        }
        if let segmentFixups = transcript.speakerFixups?.segments {
            for fixup in segmentFixups.values {
                guard let label = fixup.speaker else { continue }
                let resolved = transcript.displaySpeakerName(for: label)
                if record(resolved, at: fixup.modifiedAt, maxEntries: maxEntries) { changed = true }
                if resolved != label, record(label, at: fixup.modifiedAt, maxEntries: maxEntries) { changed = true }
            }
        }
        if let mergeFixups = transcript.speakerFixups?.merges {
            for fixup in mergeFixups.values {
                guard let label = fixup.speaker else { continue }
                let resolved = transcript.displaySpeakerName(for: label)
                if record(resolved, at: fixup.modifiedAt, maxEntries: maxEntries) { changed = true }
                if resolved != label, record(label, at: fixup.modifiedAt, maxEntries: maxEntries) { changed = true }
            }
        }
        return changed
    }

    /// Absorbs speaker names from live recordings only (trashed and tombstoned recordings are ignored).
    @discardableResult
    public mutating func record(from recordings: some Sequence<StoredRecording>, maxEntries: Int = defaultMaxEntries) -> Bool {
        var changed = false
        for recording in recordings where recording.manifest.isLive {
            for transcript in recording.transcriptsByEngine.values {
                if record(from: transcript, maxEntries: maxEntries) { changed = true }
            }
        }
        return changed
    }

    /// Returns 1-tap autocomplete suggestions in recency order, always keeping `"Me"` available unless excluded.
    /// When `query` is non-empty, prefix matches come first (in recency order), followed by substring matches.
    public func suggestions(
        matching query: String = "",
        excluding: Set<String> = [],
        includeMe: Bool = true,
        limit: Int = 12
    ) -> [String] {
        guard limit > 0 else { return [] }
        let excludedFolded = Set(excluding.map { SpeakerNameMemory.normalized($0).lowercased() })
        var ordered = entries.map(\.name)
        if includeMe, !ordered.contains(where: { $0.caseInsensitiveCompare(Transcript.meSpeakerLabel) == .orderedSame }) {
            ordered.append(Transcript.meSpeakerLabel)
        }
        ordered = ordered.filter { !excludedFolded.contains($0.lowercased()) }

        let needle = SpeakerNameMemory.normalized(query).lowercased()
        guard !needle.isEmpty else {
            return Array(ordered.prefix(limit))
        }
        let prefixMatches = ordered.filter { $0.lowercased().hasPrefix(needle) }
        let substringMatches = ordered.filter {
            let lower = $0.lowercased()
            return !lower.hasPrefix(needle) && lower.contains(needle)
        }
        return Array((prefixMatches + substringMatches).prefix(limit))
    }

    private mutating func sortAndTrim(maxEntries: Int) {
        entries.sort { lhs, rhs in
            if lhs.lastUsedAt != rhs.lastUsedAt { return lhs.lastUsedAt > rhs.lastUsedAt }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        if maxEntries > 0, entries.count > maxEntries {
            entries = Array(entries.prefix(maxEntries))
        }
    }

    public static func load(from url: URL) -> SpeakerNameHistory {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? AfterwordJSONCoding.makeDecoder().decode(SpeakerNameHistory.self, from: data) else {
            return SpeakerNameHistory()
        }
        return SpeakerNameHistory(schemaVersion: decoded.schemaVersion, entries: decoded.entries)
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try AfterwordJSONCoding.makeEncoder().encode(self)
        try data.write(to: url, options: .atomic)
    }
}
