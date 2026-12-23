import Foundation

/// Read-only command-line interface over the local synced Afterword library
/// (`~/Library/Application Support/Afterword` by default). Designed for both
/// terminal use and local coding-agent transcript queries, even while Afterword.app is closed.
public enum AfterwordCLI {
    public struct Output: Sendable, Equatable {
        public let exitCode: Int32
        public let stdout: String
        public let stderr: String

        public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    public enum ShowFormat: String, CaseIterable, Sendable {
        case text
        case timestamped
        case markdown
        case srt
        case vtt
        case json
    }

    public static func defaultRootURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["AFTERWORD_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        return appSupport.appendingPathComponent("Afterword", isDirectory: true)
    }

    public static let usageText = """
    afterword — read and search local synced Afterword recordings and transcripts

    USAGE:
      afterword status [--root PATH] [--json]
      afterword list [--since 7d|24h|30m|YYYY-MM-DD] [--device watch|iphone|mac] [--source SOURCE] [--tag TAG] [--testing] [--limit N] [--include-trash] [--root PATH] [--json]
      afterword show <id-or-prefix|latest> [--engine parakeet|cohere|whisperkit|apple-speech] [--format markdown|text|timestamped|srt|vtt|json] [--include-trash] [--root PATH]
      afterword search <query> [--since 7d|24h|30m|YYYY-MM-DD] [--device watch|iphone|mac] [--source SOURCE] [--tag TAG] [--testing] [--limit N] [--include-trash] [--root PATH] [--json]
      afterword dictation last [--limit N] [--root PATH] [--json]
      afterword mcp [--root PATH]

    OPTIONS:
      --root PATH        Override Afterword data directory (default: ~/Library/Application Support/Afterword or $AFTERWORD_DATA_DIR)
      --since WINDOW     Filter recordings on or after a relative window (30m, 24h, 7d, 2w) or ISO date (YYYY-MM-DD)
      --device DEVICE    Filter by source device: watch, iphone, or mac
      --source SOURCE    Filter by origin (repeatable, any): afterword, voicememos, jpr, files, macwhisper
      --tag TAG          Filter by tag (repeatable, all must match)
      --testing          Only recordings marked "Use for testing"
      --engine ENGINE    Select a specific transcript engine: parakeet, cohere, whisperkit, or apple-speech
      --format FORMAT    Output format for `show`: markdown (default), text, timestamped, srt, vtt, or json
      --limit N          Maximum number of results to print
      --include-trash    Include recordings currently in Trash
      --json             Emit structured JSON output
      -h, --help         Show this help message

    `afterword mcp` serves the same library read-only to MCP clients (Claude Code, Codex, Claude Desktop,
    T3 Code) over stdio: tools list_recordings, search, and get_transcript. Trash, deleted recordings,
    dictation history, and audio are never served. See docs/MCP.md.
    """

    public static func run(
        arguments: [String],
        defaultRootURL: URL = defaultRootURL(),
        now: Date = Date()
    ) async -> Output {
        guard let first = arguments.first else {
            return Output(exitCode: 0, stdout: usageText + "\n")
        }
        if first == "-h" || first == "--help" || first == "help" {
            return Output(exitCode: 0, stdout: usageText + "\n")
        }

        let subcommand = first.lowercased()
        let rest = Array(arguments.dropFirst())
        if rest.contains("-h") || rest.contains("--help") {
            return Output(exitCode: 0, stdout: usageText + "\n")
        }

        let parsed: ParsedFlags
        do {
            parsed = try parseFlags(rest, now: now)
        } catch let error as CLIError {
            return Output(exitCode: 2, stderr: "error: \(error.message)\n")
        } catch {
            return Output(exitCode: 2, stderr: "error: \(error.localizedDescription)\n")
        }

        let rootURL = parsed.rootURL ?? defaultRootURL
        if subcommand == "dictation" {
            return runDictation(rootURL: rootURL, flags: parsed)
        }
        let allRecordings = await loadRecordingsReadOnly(rootURL: rootURL)

        switch subcommand {
        case "status":
            return runStatus(rootURL: rootURL, recordings: allRecordings, asJSON: parsed.asJSON)
        case "list", "ls":
            return runList(recordings: allRecordings, flags: parsed)
        case "show":
            guard let target = parsed.positionals.first, !target.isEmpty else {
                return Output(exitCode: 2, stderr: "error: `show` requires a recording ID, prefix, or `latest`.\n")
            }
            return runShow(target: target, recordings: allRecordings, flags: parsed)
        case "mcp":
            return Output(exitCode: 2, stderr: "error: `afterword mcp` is a stdio server; run it from the `afterword` executable.\n")
        case "search":
            let query = parsed.positionals.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                return Output(exitCode: 2, stderr: "error: `search` requires a query string.\n")
            }
            return runSearch(query: query, recordings: allRecordings, flags: parsed)
        default:
            return Output(exitCode: 2, stderr: "error: unknown command '\(first)'. Run `afterword --help` for usage.\n")
        }
    }

    // MARK: - Subcommands

    private struct StatusReport: Codable {
        let dataDirectory: String
        let exists: Bool
        let liveCount: Int
        let trashedCount: Int
        let transcribedCount: Int
        let totalDurationMs: Int
        let latestRecordingId: UUID?
        let latestRecordedAt: Date?
        let latestTitle: String?
        let latestDevice: String?
    }

    private static func runStatus(rootURL: URL, recordings: [StoredRecording], asJSON: Bool) -> Output {
        let exists = FileManager.default.fileExists(atPath: rootURL.path)
        let live = recordings.filter(\.manifest.isLive)
        let trashed = recordings.filter(\.manifest.isTrashed)
        let transcribed = live.filter { !$0.transcriptsByEngine.isEmpty }
        let totalMs = live.reduce(0) { $0 + max(0, $1.manifest.durationMs) }
        let latest = live.first

        if asJSON {
            let report = StatusReport(
                dataDirectory: rootURL.path,
                exists: exists,
                liveCount: live.count,
                trashedCount: trashed.count,
                transcribedCount: transcribed.count,
                totalDurationMs: totalMs,
                latestRecordingId: latest?.id,
                latestRecordedAt: latest?.manifest.createdAt,
                latestTitle: latest.map(displayTitle(for:)),
                latestDevice: latest?.manifest.sourceDevice.displayName
            )
            return encodeJSON(report)
        }

        var lines: [String] = [
            "Data directory: \(rootURL.path)\(exists ? "" : " (not created yet)")",
            "Recordings:     \(live.count) live (\(transcribed.count) transcribed), \(trashed.count) in Trash",
            "Total audio:    \(formatDuration(milliseconds: totalMs))"
        ]
        if let latest {
            lines.append(
                "Latest:         \(shortID(latest.id)) · \(formatDate(latest.manifest.createdAt)) · "
                    + "\(latest.manifest.sourceDevice.displayName) · \(displayTitle(for: latest))"
            )
        }
        return Output(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    private struct ListItem: Codable {
        let id: UUID
        let shortId: String
        let createdAt: Date
        let device: String
        let durationMs: Int
        let title: String
        let isTrashed: Bool
        let hasLocalAudio: Bool
        let engines: [String]
        let preview: String?
        let origin: RecordingOrigin?
        let tags: [String]
        let testing: Bool
    }

    private static func runList(recordings: [StoredRecording], flags: ParsedFlags) -> Output {
        var filtered = applyFilters(recordings, flags: flags)
        if let limit = flags.limit {
            filtered = Array(filtered.prefix(limit))
        }

        if flags.asJSON {
            let items = filtered.map { rec -> ListItem in
                let engines = rec.transcriptsByEngine.keys.sorted()
                let preview = rec.preferredTranscript()?.plainText
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(160)
                return ListItem(
                    id: rec.id,
                    shortId: shortID(rec.id),
                    createdAt: rec.manifest.createdAt,
                    device: rec.manifest.sourceDevice.displayName,
                    durationMs: rec.manifest.durationMs,
                    title: displayTitle(for: rec),
                    isTrashed: rec.manifest.isTrashed,
                    hasLocalAudio: rec.hasLocalAudio,
                    engines: engines,
                    preview: preview.map(String.init),
                    origin: rec.manifest.origin,
                    tags: rec.manifest.tags ?? [],
                    testing: rec.manifest.isMarkedForTesting
                )
            }
            return encodeJSON(items)
        }

        guard !filtered.isEmpty else {
            return Output(exitCode: 0, stdout: "No matching recordings.\n")
        }

        let lines = filtered.map { rec -> String in
            let engines = rec.transcriptsByEngine.keys.sorted()
            let engineSummary = engines.isEmpty ? "no transcript" : engines.joined(separator: ",")
            let trashTag = rec.manifest.isTrashed ? " [Trash]" : ""
            return "\(shortID(rec.id))  \(formatDate(rec.manifest.createdAt))  "
                + "\(pad(rec.manifest.sourceDevice.displayName, to: 11))  "
                + "\(pad(formatDuration(milliseconds: rec.manifest.durationMs), to: 7))  "
                + "\(displayTitle(for: rec))\(trashTag)  (\(engineSummary))"
        }
        return Output(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    private static func runShow(target: String, recordings: [StoredRecording], flags: ParsedFlags) -> Output {
        let pool = flags.includeTrash
            ? recordings.filter { !$0.manifest.isTombstoned }
            : recordings.filter(\.manifest.isLive)

        let recording: StoredRecording
        if target.lowercased() == "latest" {
            guard let latest = pool.first else {
                return Output(exitCode: 1, stderr: "error: no recordings found.\n")
            }
            recording = latest
        } else if let exactUUID = UUID(uuidString: target),
                  let exact = pool.first(where: { $0.id == exactUUID }) {
            recording = exact
        } else {
            let needle = target.lowercased()
            let matches = pool.filter { $0.id.uuidString.lowercased().hasPrefix(needle) }
            guard !matches.isEmpty else {
                return Output(exitCode: 1, stderr: "error: no recording matching '\(target)'.\n")
            }
            guard matches.count == 1, let only = matches.first else {
                let ids = matches.prefix(5).map { shortID($0.id) }.joined(separator: ", ")
                return Output(exitCode: 2, stderr: "error: ambiguous prefix '\(target)' matches \(matches.count) recordings (\(ids)).\n")
            }
            recording = only
        }

        let transcript: Transcript
        if let requestedEngine = flags.engine {
            guard let matched = recording.transcriptsByEngine[requestedEngine] else {
                let available = recording.transcriptsByEngine.keys.sorted()
                let hint = available.isEmpty ? "none" : available.joined(separator: ", ")
                return Output(exitCode: 1, stderr: "error: recording \(shortID(recording.id)) has no '\(requestedEngine)' transcript (available: \(hint)).\n")
            }
            transcript = matched
        } else {
            guard let preferred = recording.preferredTranscript() else {
                return Output(exitCode: 1, stderr: "error: recording \(shortID(recording.id)) has no transcript yet.\n")
            }
            transcript = preferred
        }

        let format = flags.asJSON ? .json : (flags.format ?? .markdown)
        do {
            return Output(exitCode: 0, stdout: try renderTranscript(transcript, of: recording, format: format))
        } catch {
            return Output(exitCode: 1, stderr: "error: failed encoding transcript JSON: \(error.localizedDescription)\n")
        }
    }

    /// The exact text `afterword show` prints for `format` (shared with the MCP `get_transcript` tool).
    static func renderTranscript(_ transcript: Transcript, of recording: StoredRecording, format: ShowFormat) throws -> String {
        let title = displayTitle(for: recording)
        let engineLabel = engineDisplayName(engine: transcript.engine, model: transcript.model)
        switch format {
        case .text:
            return transcript.plainText + "\n"
        case .timestamped:
            return transcript.timestampedText + "\n"
        case .markdown:
            return transcript.markdownText(
                title: title,
                createdAt: recording.manifest.createdAt,
                deviceName: recording.manifest.sourceDevice.displayName,
                engineDisplayName: engineLabel
            )
        case .srt:
            return transcript.srtText
        case .vtt:
            return transcript.vttText
        case .json:
            return try transcript.exportedJSON(
                title: title,
                createdAt: recording.manifest.createdAt,
                deviceName: recording.manifest.sourceDevice.displayName,
                engineDisplayName: engineLabel
            )
        }
    }

    private struct SearchSnippet: Codable {
        let engine: String
        let timestamp: String
        let speaker: String?
        let text: String
    }

    private struct SearchResult: Codable {
        let id: UUID
        let shortId: String
        let createdAt: Date
        let device: String
        let durationMs: Int
        let title: String
        let matchedTitle: Bool
        let snippets: [SearchSnippet]
        let origin: RecordingOrigin?
        let tags: [String]
        let testing: Bool
    }

    private static func runSearch(query: String, recordings: [StoredRecording], flags: ParsedFlags) -> Output {
        let filtered = applyFilters(recordings, flags: flags)
        var results: [SearchResult] = searchHits(query: query, in: filtered).map { hit in
            SearchResult(
                id: hit.recording.id,
                shortId: shortID(hit.recording.id),
                createdAt: hit.recording.manifest.createdAt,
                device: hit.recording.manifest.sourceDevice.displayName,
                durationMs: hit.recording.manifest.durationMs,
                title: hit.title,
                matchedTitle: hit.matchedTitle,
                snippets: hit.snippets.map {
                    SearchSnippet(engine: $0.engine, timestamp: $0.timestamp, speaker: $0.speaker, text: $0.text)
                },
                origin: hit.recording.manifest.origin,
                tags: hit.recording.manifest.tags ?? [],
                testing: hit.recording.manifest.isMarkedForTesting
            )
        }

        if let limit = flags.limit {
            results = Array(results.prefix(limit))
        }

        if flags.asJSON {
            return encodeJSON(results)
        }

        guard !results.isEmpty else {
            return Output(exitCode: 0, stdout: "No matches for \"\(query)\".\n")
        }

        var blocks: [String] = []
        for item in results {
            var lines = [
                "\(item.shortId)  \(formatDate(item.createdAt))  \(item.device)  (\(formatDuration(milliseconds: item.durationMs)))  \(item.title)"
            ]
            for snippet in item.snippets {
                if let speaker = snippet.speaker {
                    lines.append("  [\(snippet.timestamp)] \(speaker): \(snippet.text)")
                } else {
                    lines.append("  [\(snippet.timestamp)] \(snippet.text)")
                }
            }
            blocks.append(lines.joined(separator: "\n"))
        }
        return Output(exitCode: 0, stdout: blocks.joined(separator: "\n\n") + "\n")
    }

    private struct DictationCLIItem: Codable {
        let id: UUID
        let createdAt: Date
        let text: String
        let rawText: String
        let engine: String
        let model: String?
        let style: String
        let appName: String?
        let appBundleID: String?
        let audioDurationMs: Int
        let insertion: String
    }

    private static func runDictation(rootURL: URL, flags: ParsedFlags) -> Output {
        let action = flags.positionals.first?.lowercased() ?? "last"
        guard action == "last" || action == "list" else {
            return Output(exitCode: 2, stderr: "error: unknown dictation subcommand '\(action)'. Expected `last` or `list`.\n")
        }
        let historyURL = rootURL
            .appendingPathComponent("Dictation", isDirectory: true)
            .appendingPathComponent("History.json")
        guard FileManager.default.fileExists(atPath: historyURL.path),
              let data = try? Data(contentsOf: historyURL),
              let history = try? AfterwordJSONCoding.makeDecoder().decode(DictationHistory.self, from: data) else {
            if flags.asJSON {
                return Output(exitCode: 0, stdout: action == "last" && flags.limit == nil ? "null\n" : "[]\n")
            }
            return Output(exitCode: 1, stderr: "error: no local dictation history found.\n")
        }

        let nonEmpty = history.entries.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else {
            if flags.asJSON {
                return Output(exitCode: 0, stdout: action == "last" && flags.limit == nil ? "null\n" : "[]\n")
            }
            return Output(exitCode: 1, stderr: "error: no local dictation history found.\n")
        }

        let mapItem: (DictationHistoryEntry) -> DictationCLIItem = { entry in
            DictationCLIItem(
                id: entry.id,
                createdAt: entry.createdAt,
                text: entry.text,
                rawText: entry.rawText,
                engine: entry.engineID,
                model: entry.model,
                style: entry.style.rawValue,
                appName: entry.appName,
                appBundleID: entry.appBundleID,
                audioDurationMs: entry.audioDurationMs,
                insertion: entry.insertion.rawValue
            )
        }

        if action == "last" && flags.limit == nil {
            let latest = nonEmpty[0]
            if flags.asJSON {
                return encodeJSON(mapItem(latest))
            }
            return Output(exitCode: 0, stdout: latest.text + "\n")
        }

        let limit = flags.limit ?? 10
        let slice = Array(nonEmpty.prefix(limit))
        if flags.asJSON {
            return encodeJSON(slice.map(mapItem))
        }
        let lines = slice.map { entry -> String in
            let app = entry.appName ?? "—"
            let oneLine = entry.text.replacingOccurrences(of: "\n", with: " ")
            return "\(formatDate(entry.createdAt))  \(pad(app, to: 14))  \(oneLine)"
        }
        return Output(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    // MARK: - Shared search (CLI `search` and the MCP `search` tool)

    struct SearchHit: Sendable {
        struct Snippet: Sendable, Equatable {
            let engine: String
            let startMs: Int
            let timestamp: String
            let speaker: String?
            let text: String
        }

        let recording: StoredRecording
        let title: String
        let matchedTitle: Bool
        let snippets: [Snippet]
    }

    /// Case-insensitive phrase match over each recording's title and device name, then its transcripts'
    /// segment text and speaker names (raw and renamed). Snippets come from the first transcript that
    /// matches, the preferred one first. Keeps the input order; the caller filters which recordings to search.
    static func searchHits(query: String, in recordings: [StoredRecording], maxSnippetsPerRecording: Int = 3) -> [SearchHit] {
        recordings.concurrentMap { rec -> SearchHit? in
            let title = displayTitle(for: rec)
            let matchedTitle = title.localizedCaseInsensitiveContains(query)
                || rec.manifest.sourceDevice.displayName.localizedCaseInsensitiveContains(query)
            var snippets: [SearchHit.Snippet] = []

            let orderedTranscripts: [Transcript] = {
                var list: [Transcript] = []
                if let preferred = rec.preferredTranscript() {
                    list.append(preferred)
                }
                for key in rec.transcriptsByEngine.keys.sorted() {
                    if let tx = rec.transcriptsByEngine[key], tx.engine != list.first?.engine {
                        list.append(tx)
                    }
                }
                return list
            }()

            for tx in orderedTranscripts {
                let speakerMatches = tx.orderedSpeakers.contains {
                    $0.localizedCaseInsensitiveContains(query) || tx.displaySpeakerName(for: $0).localizedCaseInsensitiveContains(query)
                }
                // One look at the whole text first: most transcripts don't have the phrase at all.
                guard speakerMatches || tx.segments.map(\.text).joined(separator: "\n").localizedCaseInsensitiveContains(query) else { continue }
                for segment in tx.segments {
                    let rawSpeaker = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displaySpeaker = rawSpeaker.flatMap { $0.isEmpty ? nil : tx.displaySpeakerName(for: $0) }
                    let matchesSegment = segment.text.localizedCaseInsensitiveContains(query)
                        || (rawSpeaker?.localizedCaseInsensitiveContains(query) == true)
                        || (displaySpeaker?.localizedCaseInsensitiveContains(query) == true)
                    if matchesSegment {
                        snippets.append(SearchHit.Snippet(
                            engine: tx.engine,
                            startMs: segment.startMs,
                            timestamp: segment.formattedStartTimestamp,
                            speaker: displaySpeaker,
                            text: segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        ))
                        if snippets.count >= maxSnippetsPerRecording { break }
                    }
                }
                if !snippets.isEmpty { break }
            }

            return matchedTitle || !snippets.isEmpty
                ? SearchHit(recording: rec, title: title, matchedTitle: matchedTitle, snippets: snippets) : nil
        }.compactMap { $0 }
    }

    // MARK: - Helpers

    private struct CLIError: Error {
        let message: String
    }

    private struct ParsedFlags {
        var rootURL: URL?
        var sinceDate: Date?
        var device: SourceDevice?
        var engine: String?
        var format: ShowFormat?
        var limit: Int?
        var includeTrash = false
        var asJSON = false
        var positionals: [String] = []
        /// `--source` / `--tag` / `--testing`, matched by `LibrarySearch` (shared with the Mac and iPhone library).
        var library = LibrarySearch()
    }

    private static func parseFlags(_ args: [String], now: Date) throws -> ParsedFlags {
        var result = ParsedFlags()
        var index = 0
        while index < args.count {
            let arg = args[index]
            func requireValue(for flag: String) throws -> String {
                guard index + 1 < args.count else {
                    throw CLIError(message: "missing value for \(flag).")
                }
                index += 1
                return args[index]
            }

            switch arg {
            case "--root":
                let path = try requireValue(for: "--root")
                result.rootURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
            case "--since":
                let raw = try requireValue(for: "--since")
                guard let cutoff = parseSince(raw, now: now) else {
                    throw CLIError(message: "invalid --since value '\(raw)'. Expected e.g. 7d, 24h, 30m, 2w, or YYYY-MM-DD.")
                }
                result.sinceDate = cutoff
            case "--device":
                let raw = try requireValue(for: "--device").lowercased()
                guard let device = sourceDevice(forAlias: raw) else {
                    throw CLIError(message: "invalid --device '\(raw)'. Expected watch, iphone, or mac.")
                }
                result.device = device
            case "--engine":
                let raw = try requireValue(for: "--engine")
                result.engine = engineID(forAlias: raw)
            case "--format":
                let raw = try requireValue(for: "--format").lowercased()
                guard let fmt = ShowFormat(rawValue: raw) else {
                    let allowed = ShowFormat.allCases.map(\.rawValue).joined(separator: ", ")
                    throw CLIError(message: "invalid --format '\(raw)'. Expected one of: \(allowed).")
                }
                result.format = fmt
            case "--limit":
                let raw = try requireValue(for: "--limit")
                guard let count = Int(raw), count > 0 else {
                    throw CLIError(message: "invalid --limit '\(raw)'. Expected a positive integer.")
                }
                result.limit = count
            case "--source":
                let raw = try requireValue(for: "--source")
                guard let filter = LibrarySourceFilter.parse(raw) else {
                    throw CLIError(message: "invalid --source '\(raw)'. Expected afterword, voicememos, jpr, files, or macwhisper.")
                }
                result.library.sources.append(filter)
            case "--tag":
                let raw = try requireValue(for: "--tag")
                guard let tag = RecordingTags.normalize(raw) else { throw CLIError(message: "invalid --tag '\(raw)'.") }
                result.library.tags.append(tag)
            case "--testing":
                result.library.testingOnly = true
            case "--include-trash":
                result.includeTrash = true
            case "--json":
                result.asJSON = true
            case "--":
                result.positionals.append(contentsOf: args[(index + 1)...])
                index = args.count
            default:
                if arg.hasPrefix("-") {
                    throw CLIError(message: "unknown option '\(arg)'.")
                }
                result.positionals.append(arg)
            }
            index += 1
        }
        return result
    }

    /// `watch`, `iphone`, or `mac` (and spellings like `apple-watch`, `phone`, `macos`), case-insensitive.
    static func sourceDevice(forAlias raw: String) -> SourceDevice? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "watch", "applewatch", "apple-watch", "apple watch": return .appleWatch
        case "iphone", "phone": return .iPhone
        case "mac", "macos": return .mac
        default: return nil
        }
    }

    /// Maps friendly engine names to stored engine IDs; anything else passes through lowercased, so an
    /// unknown engine is looked up as-is and reported missing (never swapped for another engine).
    static func engineID(forAlias raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "parakeet", "fluid": return ParakeetModelCatalog.engineID
        case "cohere", "cohere-2", "cohere2": return CohereModelCatalog.engineID
        case "whisper", "whisperkit": return WhisperModelCatalog.engineID
        case "apple", "apple-speech", "applespeech": return "apple-speech"
        default: return lowered
        }
    }

    static func parseSince(_ raw: String, now: Date) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        if let unit = trimmed.last, ["m", "h", "d", "w"].contains(unit),
           let amount = Double(trimmed.dropLast()), amount > 0 {
            let secondsPerUnit: Double
            switch unit {
            case "m": secondsPerUnit = 60
            case "h": secondsPerUnit = 3_600
            case "d": secondsPerUnit = 86_400
            case "w": secondsPerUnit = 604_800
            default: return nil
            }
            return now.addingTimeInterval(-(amount * secondsPerUnit))
        }

        let isoDay = DateFormatter()
        isoDay.calendar = Calendar(identifier: .gregorian)
        isoDay.locale = Locale(identifier: "en_US_POSIX")
        isoDay.timeZone = TimeZone.current
        isoDay.dateFormat = "yyyy-MM-dd"
        if let date = isoDay.date(from: trimmed) {
            return date
        }

        let iso8601 = ISO8601DateFormatter()
        let timestamp = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let date = iso8601.date(from: timestamp) {
            return date
        }
        // Afterword's own JSON timestamps carry milliseconds (`createdAt` from `list --json` and the MCP tools).
        iso8601.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso8601.date(from: timestamp)
    }

    private static func loadRecordingsReadOnly(rootURL: URL) async -> [StoredRecording] {
        let layout = RecordingStoreLayout(rootURL: rootURL)
        guard FileManager.default.fileExists(atPath: layout.recordingsDirectoryURL.path) else {
            return []
        }
        let repo = FileRecordingRepository(rootURL: rootURL)
        return (try? await repo.listRecordings(includeTrashed: true, includeTombstones: false)) ?? []
    }

    private static func applyFilters(_ recordings: [StoredRecording], flags: ParsedFlags) -> [StoredRecording] {
        recordings.filter { rec in
            guard !rec.manifest.isTombstoned else { return false }
            if !flags.includeTrash && !rec.manifest.isLive { return false }
            if let since = flags.sinceDate, rec.manifest.createdAt < since { return false }
            if let device = flags.device, rec.manifest.sourceDevice != device { return false }
            return flags.library.matchesMetadata(rec.manifest)
        }
    }

    static func displayTitle(for recording: StoredRecording) -> String {
        if let title = recording.manifest.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return "\(recording.manifest.sourceDevice.displayName) Recording"
    }

    static func engineDisplayName(engine: String, model: String?) -> String {
        switch engine {
        case ParakeetModelCatalog.engineID:
            if let model, let preset = ParakeetModelCatalog.preset(for: model) {
                return "Parakeet (\(preset.shortName))"
            }
            return "Parakeet"
        case CohereModelCatalog.engineID:
            if let model, let preset = CohereModelCatalog.preset(for: model) {
                return "Cohere (\(preset.shortName))"
            }
            return "Cohere"
        case WhisperModelCatalog.engineID:
            if let model {
                return "Whisper (\(WhisperModelCatalog.shortName(for: model)))"
            }
            return "Whisper"
        case "apple-speech":
            return "Apple Speech"
        default:
            return engine
        }
    }

    static func shortID(_ id: UUID) -> String {
        String(id.uuidString.prefix(8)).lowercased()
    }

    static func formatDuration(milliseconds: Int) -> String {
        let totalSeconds = max(0, Int((Double(milliseconds) / 1_000.0).rounded()))
        let hours = totalSeconds / 3_600
        let minutes = (totalSeconds % 3_600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private static func pad(_ text: String, to width: Int) -> String {
        if text.count >= width { return text }
        return text + String(repeating: " ", count: width - text.count)
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> Output {
        do {
            let data = try AfterwordJSONCoding.makeEncoder().encode(value)
            return Output(exitCode: 0, stdout: String(decoding: data, as: UTF8.self) + "\n")
        } catch {
            return Output(exitCode: 1, stderr: "error: failed encoding JSON: \(error.localizedDescription)\n")
        }
    }
}
