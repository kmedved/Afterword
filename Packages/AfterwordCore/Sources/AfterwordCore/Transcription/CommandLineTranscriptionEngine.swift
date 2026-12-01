import Foundation
#if os(macOS)
import Synchronization
#endif

public struct CommandExecutionResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? ""
    }

    public var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? ""
    }
}

/// Execution seam for external CLI transcription tools.
/// Uses `Process` directly in the unsandboxed Mac app; can be backed by `NSUserUnixTask`
/// if Mac App Store sandboxing is ever adopted.
public protocol CommandRunner: Sendable {
    func isExecutableAvailable(at executableURL: URL) async -> Bool
    func run(executableURL: URL, arguments: [String]) async throws -> CommandExecutionResult
}

#if os(macOS)
public struct ProcessCommandRunner: CommandRunner, Sendable {
    public init() {}

    public func isExecutableAvailable(at executableURL: URL) async -> Bool {
        FileManager.default.isExecutableFile(atPath: executableURL.path)
    }

    public func run(executableURL: URL, arguments: [String]) async throws -> CommandExecutionResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let launchLock = Mutex(())

        return try await withTaskCancellationHandler {
            async let stdout = Self.readToEnd(stdoutPipe.fileHandleForReading)
            async let stderr = Self.readToEnd(stderrPipe.fileHandleForReading)
            let exitCode = try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { terminated in
                    continuation.resume(returning: terminated.terminationStatus)
                }

                do {
                    try launchLock.withLock { _ in
                        try Task.checkCancellation()
                        try process.run()
                    }
                } catch {
                    process.terminationHandler = nil
                    // A failed launch leaves both write ends open in the parent.
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    continuation.resume(throwing: error)
                }
            }

            let result = try await CommandExecutionResult(exitCode: exitCode, stdout: stdout, stderr: stderr)
            try Task.checkCancellation()
            return result
        } onCancel: {
            launchLock.withLock { _ in
                if process.isRunning {
                    process.terminate()
                }
            }
        }
    }

    private static func readToEnd(_ handle: FileHandle) async throws -> Data {
        defer { try? handle.close() }
        return try await withCheckedThrowingContinuation { continuation in
            // Blocking file reads each run on a dispatch worker so both pipes can drain concurrently.
            DispatchQueue.global().async {
                continuation.resume(with: Result { try handle.readToEnd() ?? Data() })
            }
        }
    }
}
#endif

/// Parses JSON or subtitle outputs emitted by MacWhisper (`mw transcribe --format json|srt|vtt`).
public enum MacWhisperOutputParser {
    public enum Format: String, Codable, Sendable, Equatable {
        case json
        case srt
        case vtt
    }

    public static func parse(data: Data, format: Format) throws -> [TranscriptSegment] {
        switch format {
        case .json:
            return try parseJSON(data)
        case .srt:
            guard let text = String(data: data, encoding: .utf8) else {
                throw TranscriptionError.externalOutputInvalid(reason: "SRT output was not valid UTF-8.")
            }
            let segments = try SubtitleTranscriptParser.parseSRT(text)
            let padding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
            if segments.isEmpty && !text.trimmingCharacters(in: padding).isEmpty {
                throw TranscriptionError.externalOutputInvalid(reason: "SRT output contained no subtitle cues.")
            }
            return segments
        case .vtt:
            guard let text = String(data: data, encoding: .utf8) else {
                throw TranscriptionError.externalOutputInvalid(reason: "WebVTT output was not valid UTF-8.")
            }
            return try SubtitleTranscriptParser.parseVTT(text)
        }
    }

    /// Parses common MacWhisper / Whisper JSON transcript structures:
    /// - MacWhisper export with top-level text and UUID-tagged segments with millisecond `start` and `end`.
    /// - `{ "segments": [ { "start": 1.25, "end": 4.5, "text": "...", "speaker": "..." } ] }`
    /// - `{ "segments": [ { "startMs": 1250, "endMs": 4500, "text": "..." } ] }`
    /// - Top-level array of segment objects.
    public static func parseJSON(_ data: Data) throws -> [TranscriptSegment] {
        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw TranscriptionError.externalOutputInvalid(reason: "Invalid JSON output: \(error.localizedDescription)")
        }

        let rawSegments: [[String: Any]]
        let hasTopLevelText: Bool
        if let array = jsonObject as? [[String: Any]] {
            rawSegments = array
            hasTopLevelText = false
        } else if let dict = jsonObject as? [String: Any],
                  let segments = dict["segments"] as? [[String: Any]] {
            rawSegments = segments
            hasTopLevelText = dict["text"] is String
        } else {
            throw TranscriptionError.externalOutputInvalid(
                reason: "JSON output did not contain a top-level array or 'segments' array."
            )
        }

        var parsed: [TranscriptSegment] = []
        for entry in rawSegments {
            guard let rawText = entry["text"] as? String else {
                throw TranscriptionError.externalOutputInvalid(reason: "Segment missing text in JSON output.")
            }
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let macWhisperExport = hasTopLevelText && (entry["id"] as? String).flatMap(UUID.init(uuidString:)) != nil
            let startMs = extractTimestampMs(from: entry, key: "start", bareKeyUsesMilliseconds: macWhisperExport)
            let endMs = extractTimestampMs(from: entry, key: "end", bareKeyUsesMilliseconds: macWhisperExport)
            guard let startMs, let endMs else {
                throw TranscriptionError.externalOutputInvalid(
                    reason: "Segment missing start/end timestamps in JSON output."
                )
            }

            let speaker = (entry["speaker"] as? String ?? entry["speakerName"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            parsed.append(
                TranscriptSegment(
                    index: parsed.count,
                    startMs: startMs,
                    endMs: endMs,
                    text: text,
                    speaker: (speaker?.isEmpty == false) ? speaker : nil
                )
            )
        }

        return parsed
    }

    private static func extractTimestampMs(
        from dict: [String: Any],
        key: String,
        bareKeyUsesMilliseconds: Bool
    ) -> Int? {
        let msKeys = ["\(key)Ms", "\(key)_ms"]
        let millisecondKeys = bareKeyUsesMilliseconds ? msKeys + [key] : msKeys
        for key in millisecondKeys {
            if let value = dict[key] as? Int {
                return max(0, value)
            }
            if let value = dict[key] as? Double, let milliseconds = Int(exactly: value.rounded(.towardZero)) {
                return max(0, milliseconds)
            }
        }
        let secondsKeys = bareKeyUsesMilliseconds ? ["\(key)Time"] : [key, "\(key)Time"]
        for key in secondsKeys {
            if let value = dict[key] as? Double, let milliseconds = Int(exactly: (value * 1000).rounded()) {
                return max(0, milliseconds)
            }
        }
        return nil
    }
}

/// Transcription engine backed by an external CLI executable (such as MacWhisper's `mw`).
public struct CommandLineTranscriptionEngine: TranscriptionEngine, Sendable {
    public static let macWhisperDefaultExecutableURL = URL(
        fileURLWithPath: "/Applications/MacWhisper.app/Contents/MacOS/mw"
    )
    public static let macWhisperEngineID = "macwhisper-cli"

    public let descriptor: TranscriptionEngineDescriptor
    public let executableURL: URL
    public let modelIdentifier: String?
    public let outputFormat: MacWhisperOutputParser.Format
    public let includeSpeakers: Bool
    public let fallbackToSRTOnJSONFailure: Bool
    private let runner: any CommandRunner

    public init(
        id: String,
        displayName: String,
        executableURL: URL,
        modelIdentifier: String? = nil,
        outputFormat: MacWhisperOutputParser.Format = .json,
        includeSpeakers: Bool = false,
        fallbackToSRTOnJSONFailure: Bool = false,
        runner: any CommandRunner
    ) {
        self.descriptor = TranscriptionEngineDescriptor(
            id: id,
            displayName: displayName,
            kind: .commandLine,
            supportsOffline: true,
            supportsAutomaticLanguageDetection: true
        )
        self.executableURL = executableURL
        self.modelIdentifier = modelIdentifier
        self.outputFormat = outputFormat
        self.includeSpeakers = includeSpeakers
        self.fallbackToSRTOnJSONFailure = fallbackToSRTOnJSONFailure
        self.runner = runner
    }

    #if os(macOS)
    public static func macWhisper(
        executableURL: URL = macWhisperDefaultExecutableURL,
        modelIdentifier: String? = nil,
        outputFormat: MacWhisperOutputParser.Format = .json,
        includeSpeakers: Bool = false,
        fallbackToSRTOnJSONFailure: Bool = true,
        runner: any CommandRunner = ProcessCommandRunner()
    ) -> CommandLineTranscriptionEngine {
        CommandLineTranscriptionEngine(
            id: macWhisperEngineID,
            displayName: "MacWhisper",
            executableURL: executableURL,
            modelIdentifier: modelIdentifier,
            outputFormat: outputFormat,
            includeSpeakers: includeSpeakers,
            fallbackToSRTOnJSONFailure: fallbackToSRTOnJSONFailure,
            runner: runner
        )
    }
    #endif

    public func isAvailable() async -> Bool {
        await runner.isExecutableAvailable(at: executableURL)
    }

    public func buildArguments(audioURL: URL, locale: Locale?) -> [String] {
        buildArguments(audioURL: audioURL, locale: locale, format: outputFormat)
    }

    private func buildArguments(audioURL: URL, locale: Locale?, format: MacWhisperOutputParser.Format) -> [String] {
        var args = ["transcribe", "--format", format.rawValue]

        let languageCode = locale?.language.languageCode?.identifier ?? "auto"
        args.append(contentsOf: ["--language", languageCode])

        if let modelIdentifier, !modelIdentifier.isEmpty {
            args.append(contentsOf: ["--model", modelIdentifier])
        }

        args.append(includeSpeakers ? "--speakers" : "--no-speakers")
        args.append(audioURL.path)
        return args
    }

    public func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?
    ) async throws -> Transcript {
        guard await isAvailable() else {
            throw TranscriptionError.engineUnavailable(
                reason: "Executable not found or not executable at \(executableURL.path)"
            )
        }
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw TranscriptionError.unreadableAudio(reason: "Audio file does not exist at \(audioURL.path)")
        }

        let segments: [TranscriptSegment]
        do {
            segments = try await transcribeSegments(audioURL: audioURL, locale: locale, format: outputFormat)
        } catch let error as TranscriptionError where outputFormat == .json && fallbackToSRTOnJSONFailure {
            switch error {
            case .externalProcessFailed, .externalOutputInvalid:
                segments = try await transcribeSegments(audioURL: audioURL, locale: locale, format: .srt)
            default:
                throw error
            }
        }

        return Transcript(
            recordingId: recordingId,
            engine: descriptor.id,
            model: modelIdentifier,
            localeIdentifier: locale?.identifier ?? "auto",
            completedAt: Date(),
            segments: segments
        )
    }

    private func transcribeSegments(
        audioURL: URL,
        locale: Locale?,
        format: MacWhisperOutputParser.Format
    ) async throws -> [TranscriptSegment] {
        let arguments = buildArguments(audioURL: audioURL, locale: locale, format: format)
        let result: CommandExecutionResult
        do {
            try Task.checkCancellation()
            result = try await runner.run(executableURL: executableURL, arguments: arguments)
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch {
            throw TranscriptionError.failed(reason: error.localizedDescription)
        }

        if Task.isCancelled {
            throw TranscriptionError.cancelled
        }

        guard result.exitCode == 0 else {
            throw TranscriptionError.externalProcessFailed(
                exitCode: result.exitCode,
                stderr: result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        return try MacWhisperOutputParser.parse(data: result.stdout, format: format)
    }
}
