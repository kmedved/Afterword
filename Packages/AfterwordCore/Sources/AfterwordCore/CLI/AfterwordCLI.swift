import Foundation

/// Read-only command-line interface over the local synced Afterword library
/// (`~/Library/Application Support/Afterword` by default). Designed for both
/// terminal use and local coding-agent transcript queries, even while Afterword.app is closed.
public enum AfterwordCLI {
    public struct Output: Sendable, Equatable {
        public let exitCode: Int32
        public let stdout: String
        public let stderr: String

        public init(exitCode: Int32 = 0, stdout: String = "", stderr: String = "") {
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    public enum ShowFormat: String, CaseIterable, Sendable {
        case markdown, text, timestamped, srt, vtt, json

        init?(argument: String) {
            switch argument.lowercased() {
            case "md": self = .markdown
            case "plain", "txt": self = .text
            case "webvtt": self = .vtt
            case let name: self.init(rawValue: name)
            }
        }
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
    afterword — read and search local synced Afterword recordings, transcripts, summaries and notes

    USAGE:
      afterword status [--root PATH] [--json]
      afterword list [--since 7d|24h|30m|YYYY-MM-DD] [--device watch|iphone|mac] [--source SOURCE] [--tag TAG] [--testing] [--limit N] [--include-trash] [--root PATH] [--json]
      afterword show <id-or-prefix|latest> [--engine parakeet|cohere|whisperkit|apple-speech] [--format markdown|text|timestamped|srt|vtt|json] [--include-trash] [--root PATH]
      afterword show <id-or-prefix|latest> --summary [--include-trash] [--root PATH] [--json]
      afterword search <query> [--since 7d|24h|30m|YYYY-MM-DD] [--device watch|iphone|mac] [--source SOURCE] [--tag TAG] [--testing] [--limit N] [--include-trash] [--root PATH] [--json]
      afterword dictation last [--limit N] [--root PATH] [--json]
      afterword notes list [--topic NAME] [--since 7d|24h|30m|YYYY-MM-DD] [--limit N] [--include-trash] [--root PATH] [--json]
      afterword notes search <query> [--topic NAME] [--limit N] [--root PATH] [--json]
      afterword notes show <id-or-prefix|title|latest> [--include-trash] [--root PATH] [--json]
      afterword notes create <title> [text|-] [--topic NAME] [--root PATH] [--json]
      afterword notes append <id-or-prefix|title|latest> <text|-> [--root PATH] [--json]

    OPTIONS:
      --root PATH        Override Afterword data directory (default: ~/Library/Application Support/Afterword or $AFTERWORD_DATA_DIR)
      --since WINDOW     Filter recordings on or after a relative window (30m, 24h, 7d, 2w) or ISO date (YYYY-MM-DD)
      --device DEVICE    Filter by source device: watch, iphone, or mac
      --source SOURCE    Filter by origin (repeatable, any): afterword, voicememos, jpr, files, macwhisper
      --tag TAG          Filter by tag (repeatable, all must match)
      --testing          Only recordings marked "Use for testing"
      --engine ENGINE    Select a specific transcript engine: parakeet, cohere, whisperkit, or apple-speech
      --format FORMAT    Output format for `show`: markdown (default), text, timestamped, srt, vtt, or json
      --summary          With `show`: print the recording's saved AI summaries (made in the app) instead of its transcript
      --limit N          Maximum number of results to print
      --include-trash    Include recordings currently in Trash
      --topic NAME       With `notes`: only this topic, and those under it; with `notes create`: file the note there
      -                  With `notes create` and `notes append`: read the text from standard input
      --json             Emit structured JSON output
      -h, --help         Show this help message
    """

    public static func run(
        arguments: [String],
        defaultRootURL: URL = defaultRootURL(),
        now: Date = Date(),
        standardInput: () -> String = { String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }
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
        if subcommand == "notes" {
            return runNotes(rootURL: rootURL, flags: parsed, standardInput: standardInput)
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
                latestDevice: latest.map(deviceName(of:))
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
                    + "\(deviceName(of: latest)) · \(displayTitle(for: latest))"
            )
        }
        return Output(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    /// What `list` and `search` both say about a recording.
    private struct RecordingFields: Encodable {
        let id: UUID
        let shortId: String
        let createdAt: Date
        let device: String
        let durationMs: Int
        let title: String
        let origin: RecordingOrigin?
        let tags: [String]
        let testing: Bool

        init(_ recording: StoredRecording) {
            id = recording.id
            shortId = shortID(recording.id)
            createdAt = recording.manifest.createdAt
            device = deviceName(of: recording)
            durationMs = recording.manifest.durationMs
            title = displayTitle(for: recording)
            origin = recording.manifest.origin
            tags = recording.manifest.tags ?? []
            testing = recording.manifest.isMarkedForTesting
        }
    }

    private struct ListedFields: Encodable {
        let isTrashed: Bool
        let hasLocalAudio: Bool
        let engines: [String]
        let preview: String?
    }

    private static func runList(recordings: [StoredRecording], flags: ParsedFlags) -> Output {
        var filtered = applyFilters(recordings, flags: flags)
        if let limit = flags.limit {
            filtered = Array(filtered.prefix(limit))
        }

        if flags.asJSON {
            return encodeJSON(filtered.map { rec in
                JSONFields(RecordingFields(rec), ListedFields(
                    isTrashed: rec.manifest.isTrashed,
                    hasLocalAudio: rec.hasLocalAudio,
                    engines: rec.transcriptsByEngine.keys.sorted(),
                    preview: rec.preferredTranscript().map { String(opening(of: $0, upTo: 160).prefix(160)) }
                ))
            })
        }

        guard !filtered.isEmpty else {
            return Output(exitCode: 0, stdout: "No matching recordings.\n")
        }

        let lines = filtered.map { rec -> String in
            let engines = rec.transcriptsByEngine.keys.sorted()
            let engineSummary = engines.isEmpty ? "no transcript" : engines.joined(separator: ",")
            let trashTag = rec.manifest.isTrashed ? " [Trash]" : ""
            return "\(shortID(rec.id))  \(formatDate(rec.manifest.createdAt))  "
                + "\(pad(deviceName(of: rec), to: 11))  "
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

        if flags.summary {
            return renderSummaries(of: recording, asJSON: flags.asJSON)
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

    /// The summaries saved for a recording, in preset order. Read-only: summaries are only made in the app.
    private static func renderSummaries(of recording: StoredRecording, asJSON: Bool) -> Output {
        let summaries = SummaryPreset.allCases.compactMap { recording.summaries[$0] }
        if asJSON {
            return encodeJSON(summaries.map { JSONFields($0, SummaryStaleness(stale: $0.isStale(in: recording))) })
        }
        guard !summaries.isEmpty else {
            return Output(exitCode: 1, stderr: "error: recording \(shortID(recording.id)) has no saved summary. Make one in the Afterword app.\n")
        }
        var out = "# \(displayTitle(for: recording))\n"
        for summary in summaries {
            let stale = summary.isStale(in: recording) ? " · stale (the transcript changed since)" : ""
            out += "\n## \(summary.preset.title) summary\n\n"
            out += "_\(summary.providerName) · \(formatDate(summary.generatedAt)) · from \(summary.sourceEngine)\(stale)_\n\n"
            out += summary.text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        }
        return Output(exitCode: 0, stdout: out)
    }

    private struct SummaryStaleness: Encodable {
        let stale: Bool
    }

    private static func renderTranscript(_ transcript: Transcript, of recording: StoredRecording, format: ShowFormat) throws -> String {
        let title = displayTitle(for: recording)
        let deviceName = deviceName(of: recording)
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
                deviceName: deviceName,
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
                deviceName: deviceName,
                engineDisplayName: engineLabel
            )
        }
    }

    private static func runSearch(query: String, recordings: [StoredRecording], flags: ParsedFlags) -> Output {
        let hits = searchHits(query: query, in: applyFilters(recordings, flags: flags)).prefix(flags.limit ?? .max)
        if flags.asJSON {
            return encodeJSON(hits.map { JSONFields(RecordingFields($0.recording), $0.match) })
        }
        guard !hits.isEmpty else {
            return Output(exitCode: 0, stdout: "No matches for \"\(query)\".\n")
        }
        let blocks = hits.map { hit -> String in
            let manifest = hit.recording.manifest
            let heading = "\(shortID(manifest.id))  \(formatDate(manifest.createdAt))  \(deviceName(of: hit.recording))  "
                + "(\(formatDuration(milliseconds: manifest.durationMs)))  \(displayTitle(for: hit.recording))"
            let transcriptLines = hit.match.snippets.map { snippet in
                "  [\(snippet.timestamp)] " + (snippet.speaker.map { "\($0): " } ?? "") + snippet.text
            }
            let summaryLines = hit.match.summarySnippets.map { snippet in
                "  [summary:\(snippet.preset)] \(snippet.text)"
            }
            return ([heading] + transcriptLines + summaryLines).joined(separator: "\n")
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
        let history = (try? Data(contentsOf: historyURL))
            .flatMap { try? AfterwordJSONCoding.makeDecoder().decode(DictationHistory.self, from: $0) }
        let nonEmpty = (history?.entries ?? []).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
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

    // MARK: - Search

    private struct SearchHit: Sendable {
        struct Match: Encodable {
            let matchedTitle: Bool
            let snippets: [Snippet]
            let summarySnippets: [SummarySnippet]
        }

        struct Snippet: Encodable {
            let engine: String
            let startMs: Int
            let timestamp: String
            let speaker: String?
            let text: String
        }

        struct SummarySnippet: Encodable {
            let preset: String
            let text: String
        }

        let recording: StoredRecording
        let match: Match
    }

    /// Case-insensitive phrase match over each recording's title and device name, its transcripts'
    /// segment text and speaker names (raw and renamed), and its cached/synced summaries. Snippets come
    /// from the first transcript that matches (preferred first) plus matching lines from saved summaries.
    /// Keeps the input order; the caller filters which recordings to search.
    private static func searchHits(query: String, in recordings: [StoredRecording]) -> [SearchHit] {
        recordings.concurrentMap { rec -> SearchHit? in
            let matchedTitle = displayTitle(for: rec).localizedCaseInsensitiveContains(query)
                || deviceName(of: rec).localizedCaseInsensitiveContains(query)
            var snippets: [SearchHit.Snippet] = []
            let preferred = rec.preferredTranscript()
            let others = rec.transcriptsByEngine.sorted { $0.key < $1.key }.map(\.value).filter { $0.engine != preferred?.engine }

            for tx in (preferred.map { [$0] } ?? []) + others {
                let speakerMatches = tx.orderedSpeakers.contains {
                    $0.localizedCaseInsensitiveContains(query) || tx.displaySpeakerName(for: $0).localizedCaseInsensitiveContains(query)
                }
                // One look at the whole text first: most transcripts don't have the phrase at all.
                guard speakerMatches || tx.segments.map(\.text).joined(separator: "\n").localizedCaseInsensitiveContains(query) else { continue }
                for segment in tx.segments {
                    let rawSpeaker = tx.speaker(of: segment)
                    let displaySpeaker = rawSpeaker.map { tx.displaySpeakerName(for: $0) }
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
                        if snippets.count >= 3 { break }
                    }
                }
                if !snippets.isEmpty { break }
            }

            var summarySnippets: [SearchHit.SummarySnippet] = []
            for preset in SummaryPreset.allCases {
                guard let summary = rec.summaries[preset],
                      summary.text.localizedCaseInsensitiveContains(query) else { continue }
                var addedForPreset = false
                for rawLine in summary.text.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !line.isEmpty, line.localizedCaseInsensitiveContains(query) else { continue }
                    summarySnippets.append(SearchHit.SummarySnippet(preset: preset.rawValue, text: line))
                    addedForPreset = true
                    if summarySnippets.count >= 3 { break }
                }
                if !addedForPreset, summarySnippets.count < 3 {
                    let flattened = summary.text
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    if !flattened.isEmpty {
                        summarySnippets.append(SearchHit.SummarySnippet(preset: preset.rawValue, text: String(flattened.prefix(200))))
                    }
                }
                if summarySnippets.count >= 3 { break }
            }

            return matchedTitle || !snippets.isEmpty || !summarySnippets.isEmpty
                ? SearchHit(recording: rec, match: .init(matchedTitle: matchedTitle, snippets: snippets, summarySnippets: summarySnippets)) : nil
        }.compactMap { $0 }
    }

    // MARK: - Helpers

    struct CLIError: Error {
        let message: String
    }

    struct ParsedFlags {
        var rootURL: URL?
        var sinceDate: Date?
        var engine: String?
        fileprivate(set) var format: ShowFormat?
        var limit: Int?
        var includeTrash = false
        var asJSON = false
        var summary = false
        var topic: String?
        var positionals: [String] = []
        /// `--device` / `--source` / `--tag` / `--testing`, matched by `LibrarySearch` (shared with the Mac and
        /// iPhone library).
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
                guard let device = captureDevice(forAlias: raw) else {
                    throw CLIError(message: "invalid --device '\(raw)'. Expected watch, iphone, or mac.")
                }
                result.library.captureDevice = device
            case "--engine":
                let raw = try requireValue(for: "--engine")
                result.engine = engineID(forAlias: raw)
            case "--format":
                let raw = try requireValue(for: "--format").lowercased()
                guard let fmt = ShowFormat(argument: raw) else {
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
            case "--summary":
                result.summary = true
            case "--topic":
                result.topic = try requireValue(for: "--topic")
            case "--":
                result.positionals.append(contentsOf: args[(index + 1)...])
                index = args.count
            default:
                // A lone "-" is standard input, and no option has a space: that's text, such as "- [ ] milk".
                if arg.hasPrefix("-"), arg != "-", !arg.contains(where: \.isWhitespace) {
                    throw CLIError(message: "unknown option '\(arg)'.")
                }
                result.positionals.append(arg)
            }
            index += 1
        }
        return result
    }

    /// `watch`, `iphone`, or `mac` (and spellings like `apple-watch`, `phone`, `macos`), case-insensitive.
    private static func captureDevice(forAlias raw: String) -> CaptureDevice? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "watch", "applewatch", "apple-watch", "apple watch": return .appleWatch
        case "iphone", "phone": return .iPhone
        case "mac", "macos": return .mac
        default: return nil
        }
    }

    /// Maps friendly engine names to stored engine IDs; anything else passes through lowercased, so an
    /// unknown engine is looked up as-is and reported missing (never swapped for another engine).
    private static func engineID(forAlias raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "parakeet", "fluid": return ParakeetModelCatalog.engineID
        case "cohere", "cohere-2", "cohere2": return CohereModelCatalog.engineID
        case "whisper", "whisperkit": return WhisperModelCatalog.engineID
        case "apple", "apple-speech", "applespeech": return "apple-speech"
        default: return lowered
        }
    }

    private static func parseSince(_ raw: String, now: Date) -> Date? {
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
        // Afterword's own JSON timestamps carry milliseconds (`createdAt` from `list --json`).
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
            return flags.library.matchesMetadata(rec.manifest)
        }
    }

    private static func displayTitle(for recording: StoredRecording) -> String {
        if let title = recording.manifest.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let call = recording.manifest.callLabel { return call }
        let device = recording.manifest.captureDevice
        return device == .unknown ? "Imported Recording" : "\(device.displayName) Recording"
    }

    /// What it was recorded on. Not `sourceDevice`: that says Mac for an import whose device isn't known, for older
    /// builds.
    private static func deviceName(of recording: StoredRecording) -> String {
        let device = recording.manifest.captureDevice
        return device == .unknown ? "Unknown" : device.displayName
    }

    /// The transcript's beginning on one line: all of it, or more than `limit` characters.
    private static func opening(of transcript: Transcript, upTo limit: Int) -> String {
        var text = ""
        for segment in transcript.segments {
            let words = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !words.isEmpty { text += (text.isEmpty ? "" : " ") + words }
            if text.count > limit { break }
        }
        return text.replacingOccurrences(of: "\n", with: " ")
    }

    private static func engineDisplayName(engine: String, model: String?) -> String {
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

    private static func formatDuration(milliseconds: Int) -> String {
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
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private static func pad(_ text: String, to width: Int) -> String {
        if text.count >= width { return text }
        return text + String(repeating: " ", count: width - text.count)
    }

    static func encodeJSON<T: Encodable>(_ value: T) -> Output {
        do {
            let data = try AfterwordJSONCoding.makeEncoder().encode(value)
            return Output(exitCode: 0, stdout: String(decoding: data, as: UTF8.self) + "\n")
        } catch {
            return Output(exitCode: 1, stderr: "error: failed encoding JSON: \(error.localizedDescription)\n")
        }
    }
}

/// Two values' fields in one JSON object.
struct JSONFields<A: Encodable, B: Encodable>: Encodable {
    let a: A, b: B

    init(_ a: A, _ b: B) { (self.a, self.b) = (a, b) }

    func encode(to encoder: Encoder) throws {
        try a.encode(to: encoder)
        try b.encode(to: encoder)
    }
}
