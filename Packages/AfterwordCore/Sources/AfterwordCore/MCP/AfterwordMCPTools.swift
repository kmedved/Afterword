import Foundation

/// The read-only tools `afterword mcp` serves, over the same loaders, search, and exporters as the `afterword` CLI.
enum AfterwordMCPTools {
    static let all: [MCPTool] = [listRecordings, search, getTranscript]

    // Response bounds: every result stays small enough for an agent's context window.
    static let listDefaultLimit = 20
    static let listMaxLimit = 100
    static let searchDefaultLimit = 10
    static let searchMaxLimit = 50
    static let searchMaxQueryLength = 200
    static let snippetMaxCharacters = 280
    static let snippetsPerRecording = 3
    static let previewMaxCharacters = 160
    static let speakersPerRecording = 10
    static let transcriptDefaultCharacters = 40_000
    static let transcriptMinCharacters = 1_000
    static let transcriptMaxCharacters = 100_000

    private static let dateFilterHelp = "a relative window (30m, 24h, 7d, 2w), a local date YYYY-MM-DD, or an ISO-8601 timestamp"

    private static let deviceSchema: MCPJSONValue = [
        "type": "string",
        "enum": ["watch", "iphone", "mac"],
        "description": "Only recordings made on this device."
    ]

    // Library organization filters, matched by AfterwordCore's `LibrarySearch` (the same as the CLI's --source,
    // --tag and --testing and the Mac/iPhone library).
    private static let sourceSchema: MCPJSONValue = [
        "anyOf": [
            ["type": "string", "enum": ["afterword", "voicememos", "jpr", "files", "macwhisper"]],
            ["type": "array", "items": ["type": "string", "enum": ["afterword", "voicememos", "jpr", "files", "macwhisper"]], "maxItems": 5]
        ],
        "description": "Only recordings from this source (or any of these): afterword (recorded in Afterword), voicememos (Apple Voice Memos), jpr (Just Press Record), files (other imported files), macwhisper (anything that came through or also lives in MacWhisper)."
    ]

    private static let tagSchema: MCPJSONValue = [
        "anyOf": [
            ["type": "string", "maxLength": 40],
            ["type": "array", "items": ["type": "string", "maxLength": 40], "maxItems": 10]
        ],
        "description": "Only recordings with this tag (or all of these tags). A leading # is optional."
    ]

    private static let testingSchema: MCPJSONValue = [
        "type": "boolean",
        "description": "true: only recordings marked \"Use for testing\"; false: only unmarked ones."
    ]

    static let filterArgumentNames = ["since", "before", "device", "source", "tag", "testing"]

    // MARK: - list_recordings

    static let listRecordings = MCPTool(
        name: "list_recordings",
        title: "List Afterword recordings",
        description: """
        List the user's Afterword recordings (voice recordings from Apple Watch, iPhone, and Mac, transcribed \
        on-device, plus history imported from Just Press Record, Voice Memos and MacWhisper), newest first. Each item \
        has an `id`, title, recording time, device, duration, where it came from (`origin`), `tags`, whether it is \
        marked for testing, the transcript engines available, speakers, and a short preview. Use get_transcript with an `id` to read one, or search to \
        find recordings by what was said. Recordings in Trash or deleted are never listed.
        """,
        inputSchema: [
            "type": "object",
            "properties": [
                "limit": [
                    "type": "integer", "minimum": 1, "maximum": .integer(Int64(listMaxLimit)),
                    "default": .integer(Int64(listDefaultLimit)),
                    "description": "Maximum recordings to return (1–100, default 20)."
                ],
                "offset": [
                    "type": "integer", "minimum": 0, "default": 0,
                    "description": "Skip this many matching recordings, to page past `limit` (see `nextOffset`)."
                ],
                "since": [
                    "type": "string",
                    "description": .string("Only recordings made at or after this: \(dateFilterHelp).")
                ],
                "before": [
                    "type": "string",
                    "description": .string(
                        "Only recordings made before this: \(dateFilterHelp). A date means the start of that day."
                    )
                ],
                "device": deviceSchema,
                "source": sourceSchema,
                "tag": tagSchema,
                "testing": testingSchema,
                "transcribed": [
                    "type": "boolean",
                    "description": "true: only recordings that have a transcript; false: only ones still without one."
                ],
                "sort": [
                    "type": "string", "enum": ["newest", "oldest"], "default": "newest",
                    "description": "Order by recording time."
                ]
            ],
            "additionalProperties": false
        ],
        handler: { arguments, context in
            try arguments.rejectUnknown(allowed: ["limit", "offset", "transcribed", "sort"] + filterArgumentNames)
            let limit = try clampedLimit(arguments, defaultValue: listDefaultLimit, max: listMaxLimit)
            let offset = try arguments.integer("offset") ?? 0
            guard offset >= 0 else { throw MCPToolError("'offset' must be 0 or more.") }
            let filter = try RecordingFilter(arguments, now: context.now())
            let transcribed = try arguments.bool("transcribed")
            let oldestFirst: Bool
            switch try arguments.string("sort")?.lowercased() {
            case nil, "newest": oldestFirst = false
            case "oldest": oldestFirst = true
            default: throw MCPToolError("'sort' must be \"newest\" or \"oldest\".")
            }

            var matching = try await context.library.liveRecordings().filter { recording in
                guard filter.includes(recording) else { return false }
                if let transcribed, transcribed == recording.transcriptsByEngine.isEmpty { return false }
                return true
            }
            if oldestFirst {
                matching.reverse()
            }
            let page = Array(matching.dropFirst(offset).prefix(limit))
            let nextOffset = offset + page.count < matching.count ? offset + page.count : nil
            let result = ListRecordingsResult(
                total: matching.count,
                offset: offset,
                returned: page.count,
                nextOffset: nextOffset,
                timeZone: context.timeZone.identifier,
                recordings: page.map { RecordingSummary($0, timeZone: context.timeZone) }
            )
            return try jsonResult(result)
        }
    )

    struct RecordingSummary: Encodable {
        let id: UUID
        let shortId: String
        let title: String
        let createdAt: Date
        let createdAtLocal: String
        let device: String
        let durationMs: Int
        let duration: String
        let engines: [String]
        let preferredEngine: String?
        let speakers: [String]?
        let preview: String?
        let hasLocalAudio: Bool
        /// Present for imported recordings.
        let origin: OriginSummary?
        /// Present when the recording has tags.
        let tags: [String]?
        /// Present (true) when marked "Use for testing".
        let testing: Bool?

        init(_ recording: StoredRecording, timeZone: TimeZone) {
            let preferred = recording.preferredTranscript()
            let speakers = preferred.map { transcript in
                transcript.orderedSpeakers.prefix(speakersPerRecording).map { transcript.displaySpeakerName(for: $0) }
            }
            let preview = preferred?.plainText
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            id = recording.id
            shortId = AfterwordCLI.shortID(recording.id)
            title = AfterwordCLI.displayTitle(for: recording)
            createdAt = recording.manifest.createdAt
            createdAtLocal = AfterwordMCPTools.localTimestamp(recording.manifest.createdAt, timeZone: timeZone)
            device = recording.manifest.sourceDevice.displayName
            durationMs = recording.manifest.durationMs
            duration = AfterwordCLI.formatDuration(milliseconds: recording.manifest.durationMs)
            engines = recording.transcriptsByEngine.keys.sorted()
            preferredEngine = preferred?.engine
            self.speakers = (speakers?.isEmpty ?? true) ? nil : speakers
            self.preview = preview.flatMap { $0.isEmpty ? nil : AfterwordMCPTools.truncated($0, to: previewMaxCharacters) }
            hasLocalAudio = recording.hasLocalAudio
            origin = OriginSummary(recording.manifest)
            tags = recording.manifest.tags
            testing = recording.manifest.isMarkedForTesting ? true : nil
        }
    }

    /// Where an imported recording came from — source, app it passed through, capture device, other sources holding
    /// the same audio — without filenames, source IDs, or hashes. Nil for Afterword's own captures, so results stay
    /// small.
    struct OriginSummary: Encodable {
        let source: String
        let via: String?
        let captureDevice: String
        let alsoIn: [String]?

        init?(_ manifest: RecordingManifest) {
            guard let origin = manifest.origin, origin.app != .afterword else { return nil }
            source = LibrarySource.of(manifest) == .otherFiles ? origin.app.displayName : LibrarySource.of(manifest).displayName
            via = origin.via?.displayName
            captureDevice = origin.captureDevice.rawValue
            alsoIn = origin.alsoIn.map { $0.map(\.displayName) }
        }
    }

    struct ListRecordingsResult: Encodable {
        let total: Int
        let offset: Int
        let returned: Int
        let nextOffset: Int?
        let timeZone: String
        let recordings: [RecordingSummary]
    }

    // MARK: - search

    static let search = MCPTool(
        name: "search",
        title: "Search Afterword recordings",
        description: """
        Search the user's Afterword recordings by title, device, speaker name, and transcript text. Matching is a \
        case-insensitive match of the exact query text, so use a short distinctive keyword or phrase (search again \
        with another word rather than a long sentence). Returns matching recordings newest first, each with up to 3 \
        timestamped, speaker-labeled snippets; use get_transcript with the `id` to read the full transcript. \
        Recordings in Trash or deleted are never searched.
        """,
        inputSchema: [
            "type": "object",
            "properties": [
                "query": [
                    "type": "string", "minLength": 1, "maxLength": .integer(Int64(searchMaxQueryLength)),
                    "description": "Keyword or phrase to find (case-insensitive)."
                ],
                "limit": [
                    "type": "integer", "minimum": 1, "maximum": .integer(Int64(searchMaxLimit)),
                    "default": .integer(Int64(searchDefaultLimit)),
                    "description": "Maximum recordings to return (1–50, default 10)."
                ],
                "since": [
                    "type": "string",
                    "description": .string("Only recordings made at or after this: \(dateFilterHelp).")
                ],
                "before": [
                    "type": "string",
                    "description": .string(
                        "Only recordings made before this: \(dateFilterHelp). A date means the start of that day."
                    )
                ],
                "device": deviceSchema,
                "source": sourceSchema,
                "tag": tagSchema,
                "testing": testingSchema
            ],
            "required": ["query"],
            "additionalProperties": false
        ],
        handler: { arguments, context in
            try arguments.rejectUnknown(allowed: ["query", "limit"] + filterArgumentNames)
            guard let query = try arguments.string("query", maxLength: searchMaxQueryLength) else {
                throw MCPToolError("'query' is required: a keyword or phrase to find.")
            }
            let limit = try clampedLimit(arguments, defaultValue: searchDefaultLimit, max: searchMaxLimit)
            let filter = try RecordingFilter(arguments, now: context.now())

            let candidates = try await context.library.liveRecordings().filter(filter.includes)
            let hits = AfterwordCLI.searchHits(query: query, in: candidates, maxSnippetsPerRecording: snippetsPerRecording)
            let result = SearchResult(
                query: query,
                total: hits.count,
                returned: min(limit, hits.count),
                timeZone: context.timeZone.identifier,
                results: hits.prefix(limit).map { hit in
                    SearchMatch(
                        id: hit.recording.id,
                        shortId: AfterwordCLI.shortID(hit.recording.id),
                        title: hit.title,
                        createdAt: hit.recording.manifest.createdAt,
                        createdAtLocal: localTimestamp(hit.recording.manifest.createdAt, timeZone: context.timeZone),
                        device: hit.recording.manifest.sourceDevice.displayName,
                        durationMs: hit.recording.manifest.durationMs,
                        duration: AfterwordCLI.formatDuration(milliseconds: hit.recording.manifest.durationMs),
                        matchedTitle: hit.matchedTitle,
                        snippets: hit.snippets.map { snippet in
                            SearchSnippet(
                                engine: snippet.engine,
                                timestamp: snippet.timestamp,
                                startMs: snippet.startMs,
                                speaker: snippet.speaker,
                                text: excerpt(snippet.text, around: query, maxCharacters: snippetMaxCharacters)
                            )
                        },
                        origin: OriginSummary(hit.recording.manifest),
                        tags: hit.recording.manifest.tags,
                        testing: hit.recording.manifest.isMarkedForTesting ? true : nil
                    )
                }
            )
            return try jsonResult(result)
        }
    )

    struct SearchSnippet: Encodable {
        let engine: String
        let timestamp: String
        let startMs: Int
        let speaker: String?
        let text: String
    }

    struct SearchMatch: Encodable {
        let id: UUID
        let shortId: String
        let title: String
        let createdAt: Date
        let createdAtLocal: String
        let device: String
        let durationMs: Int
        let duration: String
        let matchedTitle: Bool
        let snippets: [SearchSnippet]
        let origin: OriginSummary?
        let tags: [String]?
        let testing: Bool?
    }

    struct SearchResult: Encodable {
        let query: String
        let total: Int
        let returned: Int
        let timeZone: String
        let results: [SearchMatch]
    }

    // MARK: - get_transcript

    enum TranscriptFormat: String, CaseIterable {
        case markdown, plain, timestamped, srt, vtt, json

        init?(argument: String) {
            switch argument.lowercased() {
            case "markdown", "md": self = .markdown
            case "plain", "text", "txt": self = .plain
            case "timestamped": self = .timestamped
            case "srt": self = .srt
            case "vtt", "webvtt": self = .vtt
            case "json": self = .json
            default: return nil
            }
        }

        var showFormat: AfterwordCLI.ShowFormat {
            switch self {
            case .markdown: .markdown
            case .plain: .text
            case .timestamped: .timestamped
            case .srt: .srt
            case .vtt: .vtt
            case .json: .json
            }
        }
    }

    static let getTranscript = MCPTool(
        name: "get_transcript",
        title: "Read an Afterword transcript",
        description: """
        Read one recording's transcript. `id` is an `id` from list_recordings or search (a unique prefix of at \
        least 6 characters, or "latest", also works). Without `engine`, returns the most recent transcript; with \
        `engine`, returns that engine's transcript or an error if the recording has none from it (never another \
        engine's). Default format is Markdown with title, date, engine, and timestamped, speaker-labeled lines. Long \
        transcripts come in parts of up to `max_characters`; the last content block gives the arguments for the next \
        part, including a `revision`, so a transcript that changed in between is reported instead of misread.
        """,
        inputSchema: [
            "type": "object",
            "properties": [
                "id": [
                    "type": "string",
                    "description": "Recording ID from list_recordings or search, a unique ID prefix, or \"latest\"."
                ],
                "engine": [
                    "type": "string",
                    "description": "Transcript engine to read: parakeet, cohere, whisperkit, or apple-speech (see `engines` in list_recordings)."
                ],
                "format": [
                    "type": "string",
                    "enum": .array(TranscriptFormat.allCases.map { .string($0.rawValue) }),
                    "default": "markdown",
                    "description": "markdown (default), plain text, timestamped lines, srt, vtt, or Afterword's versioned json export."
                ],
                "offset": [
                    "type": "integer", "minimum": 0, "default": 0,
                    "description": "Character offset to start from, to continue a long transcript."
                ],
                "max_characters": [
                    "type": "integer",
                    "minimum": .integer(Int64(transcriptMinCharacters)),
                    "maximum": .integer(Int64(transcriptMaxCharacters)),
                    "default": .integer(Int64(transcriptDefaultCharacters)),
                    "description": "Largest part to return (1000–100000 characters, default 40000)."
                ],
                "revision": [
                    "type": "string",
                    "description": "When continuing, the `revision` given with the previous part. If the transcript changed since (renamed, re-transcribed), the call fails; read it again from offset 0."
                ]
            ],
            "required": ["id"],
            "additionalProperties": false
        ],
        handler: { arguments, context in
            try arguments.rejectUnknown(allowed: ["id", "engine", "format", "offset", "max_characters", "revision"])
            guard let rawID = try arguments.string("id", maxLength: 64) else {
                throw MCPToolError("'id' is required: a recording ID from list_recordings or search, or \"latest\".")
            }
            let requestedEngine = try arguments.string("engine", maxLength: 64).map(AfterwordCLI.engineID(forAlias:))
            let format: TranscriptFormat
            if let rawFormat = try arguments.string("format", maxLength: 32) {
                guard let parsed = TranscriptFormat(argument: rawFormat) else {
                    let allowed = TranscriptFormat.allCases.map(\.rawValue).joined(separator: ", ")
                    throw MCPToolError("Unknown format '\(MCPToolArguments.clipped(rawFormat))'. Use one of: \(allowed).")
                }
                format = parsed
            } else {
                format = .markdown
            }
            let offset = try arguments.integer("offset") ?? 0
            guard offset >= 0 else { throw MCPToolError("'offset' must be 0 or more.") }
            let maxCharacters = min(
                max(try arguments.integer("max_characters") ?? transcriptDefaultCharacters, transcriptMinCharacters),
                transcriptMaxCharacters
            )
            let expectedRevision = try arguments.string("revision", maxLength: 64)?.lowercased()

            let recording = try await context.library.resolve(rawID)
            let available = recording.transcriptsByEngine.keys.sorted()
            let transcript: Transcript
            if let requestedEngine {
                // Invariant 5: an explicit engine is served exactly or refused, never swapped for another.
                guard let exact = recording.transcriptsByEngine[requestedEngine] else {
                    let hint = available.isEmpty ? "none yet" : available.joined(separator: ", ")
                    throw MCPToolError(
                        "Recording \(recording.id.uuidString) has no '\(MCPToolArguments.clipped(requestedEngine))' "
                            + "transcript (available: \(hint))."
                    )
                }
                transcript = exact
            } else {
                guard let preferred = recording.preferredTranscript() else {
                    throw MCPToolError("Recording \(recording.id.uuidString) has no transcript yet.")
                }
                transcript = preferred
            }

            let rendered: String
            do {
                rendered = try AfterwordCLI.renderTranscript(transcript, of: recording, format: format.showFormat)
            } catch {
                throw MCPToolError("Could not render the transcript as \(format.rawValue).")
            }
            // Offsets index this exact rendering. If it changed between parts (a synced rename, a better model's
            // transcript, a renamed speaker), an old offset would land mid-line, so refuse it instead.
            let revision = String(AudioDigest.sha256Hex(data: Data(rendered.utf8)).prefix(12))
            if let expectedRevision, expectedRevision != revision {
                throw MCPToolError(
                    "This transcript changed since the earlier part was read (revision \(revision), not "
                        + "\(MCPToolArguments.clipped(expectedRevision))). Read it again from offset 0."
                )
            }
            let page = try TranscriptPage(
                rendered,
                offset: offset,
                maxCharacters: maxCharacters,
                cueSeparated: format == .srt || format == .vtt
            )

            var info = [
                "Afterword recording \(recording.id.uuidString) · \(AfterwordCLI.displayTitle(for: recording)) · "
                    + "\(localTimestamp(recording.manifest.createdAt, timeZone: context.timeZone)) · "
                    + "\(recording.manifest.sourceDevice.displayName) · "
                    + "\(AfterwordCLI.formatDuration(milliseconds: recording.manifest.durationMs))",
                "Transcript: engine \(transcript.engine) (\(AfterwordCLI.engineDisplayName(engine: transcript.engine, model: transcript.model))) · "
                    + "format \(format.rawValue) · characters \(page.start)–\(page.end) of \(page.total)"
            ]
            let others = available.filter { $0 != transcript.engine }
            if !others.isEmpty {
                info.append("Other engines on this recording: \(others.joined(separator: ", ")).")
            }
            if let next = page.nextOffset {
                info.append(
                    "More remains. To continue, call get_transcript with {\"id\": \"\(recording.id.uuidString)\", "
                        + "\"engine\": \"\(transcript.engine)\", \"format\": \"\(format.rawValue)\", \"offset\": \(next), "
                        + "\"revision\": \"\(revision)\""
                        + (maxCharacters == transcriptDefaultCharacters ? "" : ", \"max_characters\": \(maxCharacters)")
                        + "}."
                )
            }
            return .text(page.text, info.joined(separator: "\n"))
        }
    )

    /// A window of a rendered transcript, cut at a line break (or at a cue break for SRT and WebVTT) so no
    /// line is split, unless one line alone is longer than the window. Offsets count Swift `Character`s.
    struct TranscriptPage {
        let text: String
        let start: Int
        let end: Int
        let total: Int
        var nextOffset: Int? { end < total ? end : nil }

        init(_ rendered: String, offset: Int, maxCharacters: Int, cueSeparated: Bool) throws {
            let total = rendered.count
            guard offset < total || (offset == 0 && total == 0) else {
                throw MCPToolError("'offset' \(offset) is past the end of this transcript (\(total) characters).")
            }
            let startIndex = rendered.index(rendered.startIndex, offsetBy: offset)
            var cut = rendered.index(startIndex, offsetBy: maxCharacters, limitedBy: rendered.endIndex) ?? rendered.endIndex
            if cut < rendered.endIndex {
                let window = rendered[startIndex..<cut]
                if cueSeparated, let blank = window.range(of: "\n\n", options: .backwards) {
                    cut = blank.upperBound
                } else if let newline = window.lastIndex(of: "\n") {
                    cut = rendered.index(after: newline)
                }
            }
            self.text = String(rendered[startIndex..<cut])
            self.start = offset
            self.end = offset + text.count
            self.total = total
        }
    }

    // MARK: - Shared helpers

    struct RecordingFilter {
        var since: Date?
        var before: Date?
        var device: SourceDevice?
        /// `source` / `tag` (shared `LibrarySearch` matching) and the optional testing mark.
        var library = LibrarySearch()
        var testing: Bool?

        init(_ arguments: MCPToolArguments, now: Date) throws {
            if let raw = try arguments.string("since", maxLength: 64) {
                guard let date = AfterwordCLI.parseSince(raw, now: now) else {
                    throw MCPToolError("Invalid 'since' '\(MCPToolArguments.clipped(raw))'. Use \(dateFilterHelp).")
                }
                since = date
            }
            if let raw = try arguments.string("before", maxLength: 64) {
                guard let date = AfterwordCLI.parseSince(raw, now: now) else {
                    throw MCPToolError("Invalid 'before' '\(MCPToolArguments.clipped(raw))'. Use \(dateFilterHelp).")
                }
                before = date
            }
            if let raw = try arguments.string("device", maxLength: 32) {
                guard let parsed = AfterwordCLI.sourceDevice(forAlias: raw) else {
                    throw MCPToolError("Invalid 'device' '\(MCPToolArguments.clipped(raw))'. Use watch, iphone, or mac.")
                }
                device = parsed
            }
            for raw in try Self.strings(arguments, "source", maxItems: 5) {
                guard let filter = LibrarySourceFilter.parse(raw) else {
                    throw MCPToolError("Invalid 'source' '\(MCPToolArguments.clipped(raw))'. Use afterword, voicememos, jpr, files, or macwhisper.")
                }
                library.sources.append(filter)
            }
            for raw in try Self.strings(arguments, "tag", maxItems: 10) {
                guard let tag = RecordingTags.normalize(raw) else {
                    throw MCPToolError("Invalid 'tag' '\(MCPToolArguments.clipped(raw))'.")
                }
                library.tags.append(tag)
            }
            testing = try arguments.bool("testing")
        }

        /// A string or an array of strings (null and absent are empty).
        static func strings(_ arguments: MCPToolArguments, _ key: String, maxItems: Int) throws -> [String] {
            guard let value = arguments.values[key], !value.isNull else { return [] }
            if let items = value.arrayValue {
                guard items.count <= maxItems else { throw MCPToolError("'\(key)' takes at most \(maxItems) values.") }
                return try items.map { item in
                    guard let text = item.stringValue, text.count <= 64 else {
                        throw MCPToolError("'\(key)' must be a string or an array of strings.")
                    }
                    return text
                }
            }
            guard let text = try arguments.string(key, maxLength: 64) else { return [] }
            return [text]
        }

        func includes(_ recording: StoredRecording) -> Bool {
            if let since, recording.manifest.createdAt < since { return false }
            if let before, recording.manifest.createdAt >= before { return false }
            if let device, recording.manifest.sourceDevice != device { return false }
            if let testing, recording.manifest.isMarkedForTesting != testing { return false }
            return library.matchesMetadata(recording.manifest)
        }
    }

    private static func clampedLimit(_ arguments: MCPToolArguments, defaultValue: Int, max maximum: Int) throws -> Int {
        guard let limit = try arguments.integer("limit") else { return defaultValue }
        guard limit >= 1 else { throw MCPToolError("'limit' must be at least 1.") }
        return min(limit, maximum)
    }

    private static func jsonResult<T: Encodable>(_ value: T) throws -> MCPToolResult {
        let data = try AfterwordJSONCoding.makeEncoder().encode(value)
        return .text(String(decoding: data, as: UTF8.self))
    }

    static func localTimestamp(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func truncated(_ text: String, to limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }

    /// At most `maxCharacters` of `text`, centered on the first match of `query` when the text is longer.
    static func excerpt(_ text: String, around query: String, maxCharacters: Int) -> String {
        guard text.count > maxCharacters else { return text }
        guard let match = text.range(of: query, options: [.caseInsensitive], locale: .current) else {
            return truncated(text, to: maxCharacters)
        }
        let matchStart = text.distance(from: text.startIndex, to: match.lowerBound)
        let matchLength = text.distance(from: match.lowerBound, to: match.upperBound)
        let budget = maxCharacters - 2 // room for a leading and a trailing ellipsis
        var startOffset = max(0, matchStart - max(0, (budget - matchLength) / 2))
        startOffset = min(startOffset, max(0, text.count - budget))
        let start = text.index(text.startIndex, offsetBy: startOffset)
        let end = text.index(start, offsetBy: budget, limitedBy: text.endIndex) ?? text.endIndex
        var result = String(text[start..<end])
        if start > text.startIndex { result = "…" + result }
        if end < text.endIndex { result += "…" }
        return result
    }
}
