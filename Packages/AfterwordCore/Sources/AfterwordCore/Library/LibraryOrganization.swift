import Foundation

// Library organization shared by the Mac sidebar, the iPhone filter sheet, and the `afterword` CLI:
// automatic Sources (from `RecordingManifest.origin`), user Tags, the "Use for testing" mark, month sections by
// recording date, paired-capture rows, and structured search (`source:jpr tag:meetings is:testing free text`).
// Everything here reads manifest metadata only, so filtering never downloads audio.

/// Canonical tag spelling: trimmed, without a leading `#`, inner whitespace collapsed, lowercased, ≤ 40 characters,
/// deduplicated and sorted, so the same tag typed on two devices is one tag.
public enum RecordingTags {
    public static let maxLength = 40

    public static func normalize(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasPrefix("#") { value.removeFirst() }
        let collapsed = value
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(maxLength))
    }

    public static func normalized(_ tags: [String]) -> [String] {
        Array(Set(tags.compactMap(normalize))).sorted()
    }
}

/// The automatic Sources section of the library, derived from `RecordingManifest.origin`.
public enum LibrarySource: String, CaseIterable, Sendable, Hashable, Identifiable, Codable {
    case afterword
    case voiceMemos
    case justPressRecord
    /// MacWhisper file imports, single-file imports, and anything else.
    case otherFiles

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .afterword: return "Afterword"
        case .voiceMemos: return "Voice Memos"
        case .justPressRecord: return "Just Press Record"
        case .otherFiles: return "Other files"
        }
    }

    public var symbol: String {
        switch self {
        case .afterword: return "waveform"
        case .voiceMemos: return "mic"
        case .justPressRecord: return "record.circle"
        case .otherFiles: return "doc"
        }
    }

    public static func of(_ manifest: RecordingManifest) -> LibrarySource {
        switch manifest.originApp {
        case .afterword: return .afterword
        case .voiceMemos: return .voiceMemos
        case .justPressRecord: return .justPressRecord
        case .macWhisper, .file: return .otherFiles
        }
    }
}

/// One `source:` term. `macwhisper` also matches recordings that merely passed through (or also live in) MacWhisper.
public enum LibrarySourceFilter: Sendable, Hashable {
    case source(LibrarySource)
    case passedThrough(RecordingOriginApp)

    public static func parse(_ raw: String) -> LibrarySourceFilter? {
        switch raw.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "") {
        case "afterword", "aw": return .source(.afterword)
        case "voicememos", "voicememo", "vm", "memos": return .source(.voiceMemos)
        case "jpr", "justpressrecord", "justpress": return .source(.justPressRecord)
        case "files", "file", "other", "otherfiles": return .source(.otherFiles)
        case "macwhisper", "mw": return .passedThrough(.macWhisper)
        default: return nil
        }
    }

    public func matches(_ manifest: RecordingManifest) -> Bool {
        switch self {
        case .source(let source):
            return LibrarySource.of(manifest) == source
        case .passedThrough(let app):
            guard let origin = manifest.origin else { return app == .afterword }
            return origin.app == app || origin.via == app || (origin.alsoIn ?? []).contains(app)
        }
    }
}

/// Parsed library search: structured terms plus free text. Unknown `key:value` terms stay in the free text.
public struct LibrarySearch: Sendable, Equatable {
    public var sources: [LibrarySourceFilter] = []
    public var tags: [String] = []
    public var testingOnly = false
    public var captureDevice: CaptureDevice?
    public var text: String = ""

    public init(
        sources: [LibrarySourceFilter] = [],
        tags: [String] = [],
        testingOnly: Bool = false,
        captureDevice: CaptureDevice? = nil,
        text: String = ""
    ) {
        self.sources = sources
        self.tags = tags
        self.testingOnly = testingOnly
        self.captureDevice = captureDevice
        self.text = text
    }

    public static func parse(_ raw: String) -> LibrarySearch {
        var result = LibrarySearch()
        var freeWords: [String] = []
        // A quoted tag may contain spaces (`tag:"team sync"`). A quote not closed yet runs to the end, so the
        // results stay put while it is typed.
        for match in raw.matches(of: /(tag:|#)["“”]([^"“”]*)["“”]?|\S+/.ignoresCase()) {
            let word = if let key = match.1, let value = match.2 { "\(key)\(value)" } else { String(match.0) }
            let lower = word.lowercased()
            if lower.hasPrefix("source:"), let filter = LibrarySourceFilter.parse(String(word.dropFirst(7))) {
                result.sources.append(filter)
            } else if lower.hasPrefix("tag:"), let tag = RecordingTags.normalize(String(word.dropFirst(4))) {
                result.tags.append(tag)
            } else if word.hasPrefix("#"), word.count > 1, let tag = RecordingTags.normalize(word) {
                result.tags.append(tag)
            } else if lower == "is:testing" || lower == "testing:yes" || lower == "testing:true" {
                result.testingOnly = true
            } else if lower.hasPrefix("device:"), let device = Self.parseDevice(String(lower.dropFirst(7))) {
                result.captureDevice = device
            } else {
                freeWords.append(word)
            }
        }
        result.text = freeWords.joined(separator: " ")
        return result
    }

    static func parseDevice(_ raw: String) -> CaptureDevice? {
        switch raw {
        case "watch", "applewatch", "apple-watch": return .appleWatch
        case "iphone", "phone": return .iPhone
        case "mac", "macos": return .mac
        case "unknown": return .unknown
        default: return nil
        }
    }

    public var hasStructuredTerms: Bool {
        !sources.isEmpty || !tags.isEmpty || testingOnly || captureDevice != nil
    }

    /// Metadata-only match (sources OR'ed, tags AND'ed). Free text is matched by the caller against titles and
    /// transcripts.
    public func matchesMetadata(_ manifest: RecordingManifest) -> Bool {
        if !sources.isEmpty, !sources.contains(where: { $0.matches(manifest) }) { return false }
        if !tags.isEmpty {
            let own = Set(manifest.tags ?? [])
            if !tags.allSatisfy(own.contains) { return false }
        }
        if testingOnly, !manifest.isMarkedForTesting { return false }
        if let captureDevice, manifest.captureDevice != captureDevice { return false }
        return true
    }
}

/// The words and speaker names of a recording's transcripts, or what someone typed to find in them, folded once for
/// case-insensitive search.
public struct SearchText: Sendable, Equatable {
    private let bytes: [UInt8]

    public init(_ text: String) {
        bytes = Array(text.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: .current).utf8)
    }

    public init(_ transcripts: some Sequence<Transcript>) {
        self.init(transcripts.flatMap { transcript in
            transcript.segments.map(\.text)
                + transcript.orderedSpeakers.flatMap { [$0, transcript.displaySpeakerName(for: $0)] }
        }.joined(separator: "\n"))
    }

    public func contains(_ needle: SearchText) -> Bool {
        bytes.withUnsafeBytes { text in
            needle.bytes.withUnsafeBytes { memmem(text.baseAddress, text.count, $0.baseAddress, $0.count) != nil }
        }
    }
}

/// The last search over one library list, kept until the query changes or `invalidate()` says the list did. Matching
/// free text reads every transcript, and the library redraws many times a second while audio plays or records.
public struct LibrarySearchResult<Item> {
    private var last: (query: String, items: [Item])?

    public init() {}

    public mutating func items(for query: String, search: () -> [Item]) -> [Item] {
        if let last, last.query == query { return last.items }
        let items = search()
        last = (query, items)
        return items
    }

    /// Call whenever the searched list changes.
    public mutating func invalidate() {
        last = nil
    }
}

/// A sidebar slice of the library.
public enum LibraryScope: Sendable, Hashable {
    case all
    case testing
    case source(LibrarySource)
    case tag(String)
    case trash

    public func includes(_ manifest: RecordingManifest) -> Bool {
        switch self {
        case .all: return manifest.isLive
        case .testing: return manifest.isLive && manifest.isMarkedForTesting
        case .source(let source): return manifest.isLive && LibrarySource.of(manifest) == source
        case .tag(let tag): return manifest.isLive && (manifest.tags ?? []).contains(tag)
        case .trash: return manifest.isTrashed
        }
    }
}

/// Counts for the sidebar (live recordings only).
public struct LibraryCounts: Sendable, Equatable {
    public var all = 0
    public var testing = 0
    public var bySource: [LibrarySource: Int] = [:]
    public var byTag: [String: Int] = [:]

    public init(manifests: [RecordingManifest]) {
        for manifest in manifests where manifest.isLive {
            all += 1
            if manifest.isMarkedForTesting { testing += 1 }
            bySource[LibrarySource.of(manifest), default: 0] += 1
            for tag in manifest.tags ?? [] { byTag[tag, default: 0] += 1 }
        }
    }

    /// Sources that have at least one recording, plus Afterword always, in sidebar order.
    public var visibleSources: [LibrarySource] {
        LibrarySource.allCases.filter { $0 == .afterword || (bySource[$0] ?? 0) > 0 }
    }

    public var tags: [String] {
        byTag.keys.sorted()
    }
}

/// One row of the library list: a recording, plus any simultaneous captures of the same event (same
/// `captureGroupID`) folded under it as "paired".
public struct LibraryRow<Item: Sendable>: Sendable, Identifiable {
    public let id: UUID
    public let primary: Item
    public let paired: [Item]

    public init(id: UUID, primary: Item, paired: [Item]) {
        self.id = id
        self.primary = primary
        self.paired = paired
    }
}

/// A month of rows, newest first, keyed by the recording date (`createdAt`, which is the original capture time
/// for imports).
public struct LibraryMonthSection<Item: Sendable>: Sendable, Identifiable {
    /// `yyyy-MM`.
    public let id: String
    public let monthStart: Date
    public let rows: [LibraryRow<Item>]

    public init(id: String, monthStart: Date, rows: [LibraryRow<Item>]) {
        self.id = id
        self.monthStart = monthStart
        self.rows = rows
    }
}

public enum LibraryGrouping {
    /// Folds recordings sharing a `captureGroupID` into one row. The primary is the closest-to-the-microphone
    /// source, then the longer recording, then the lower UUID (deterministic). Order follows `items`.
    public static func rows<Item: Sendable>(
        _ items: [Item],
        manifest: (Item) -> RecordingManifest
    ) -> [LibraryRow<Item>] {
        var groups: [UUID: [Item]] = [:]
        for item in items {
            if let group = manifest(item).captureGroupID {
                groups[group, default: []].append(item)
            }
        }
        var emittedGroups: Set<UUID> = []
        var rows: [LibraryRow<Item>] = []
        for item in items {
            let m = manifest(item)
            guard let group = m.captureGroupID, let members = groups[group], members.count > 1 else {
                rows.append(LibraryRow(id: m.id, primary: item, paired: []))
                continue
            }
            guard emittedGroups.insert(group).inserted else { continue }
            let sorted = members.sorted { lhs, rhs in
                let l = manifest(lhs), r = manifest(rhs)
                if l.originApp.precedence != r.originApp.precedence {
                    return l.originApp.precedence > r.originApp.precedence
                }
                if l.durationMs != r.durationMs { return l.durationMs > r.durationMs }
                return l.id.uuidString < r.id.uuidString
            }
            rows.append(LibraryRow(id: manifest(sorted[0]).id, primary: sorted[0], paired: Array(sorted.dropFirst())))
        }
        return rows
    }

    /// Month sections, newest month first; rows inside a month newest first.
    public static func byMonth<Item: Sendable>(
        _ items: [Item],
        calendar: Calendar = .current,
        manifest: (Item) -> RecordingManifest
    ) -> [LibraryMonthSection<Item>] {
        let sorted = items.sorted { lhs, rhs in
            let l = manifest(lhs), r = manifest(rhs)
            if l.createdAt != r.createdAt { return l.createdAt > r.createdAt }
            return l.id.uuidString < r.id.uuidString
        }
        var order: [String] = []
        var buckets: [String: (start: Date, items: [Item])] = [:]
        for item in sorted {
            let date = manifest(item).createdAt
            let components = calendar.dateComponents([.year, .month], from: date)
            let key = String(format: "%04d-%02d", components.year ?? 0, components.month ?? 0)
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = (calendar.date(from: components) ?? date, [])
            }
            buckets[key]?.items.append(item)
        }
        return order.map { key in
            let bucket = buckets[key]!
            return LibraryMonthSection(id: key, monthStart: bucket.start, rows: rows(bucket.items, manifest: manifest))
        }
    }
}

public enum LibraryOriginDescription {
    /// "Voice Memos, via MacWhisper · Apple Watch", "Just Press Record · also in MacWhisper",
    /// "Afterword · Apple Watch", "Just Press Record · device unknown".
    public static func line(for manifest: RecordingManifest) -> String {
        var head = manifest.originApp.displayName
        if let via = manifest.origin?.via, via != manifest.originApp {
            head += ", via \(via.displayName)"
        }
        var parts = [head]
        let also = (manifest.origin?.alsoIn ?? []).filter { $0 != manifest.originApp && $0 != manifest.origin?.via }
        if !also.isEmpty {
            parts.append("also in " + also.map(\.displayName).joined(separator: ", "))
        } else {
            parts.append(manifest.captureDevice.displayName)
        }
        return parts.joined(separator: " · ")
    }
}
