import Foundation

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

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { terminated in
                    let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    continuation.resume(
                        returning: CommandExecutionResult(
                            exitCode: terminated.terminationStatus,
                            stdout: stdoutData,
                            stderr: stderrData
                        )
                    )
                }

                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            if process.isRunning {
                process.terminate()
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
            return try SubtitleTranscriptParser.parseSRT(text)
        case .vtt:
            guard let text = String(data: data, encoding: .utf8) else {
                throw TranscriptionError.externalOutputInvalid(reason: "WebVTT output was not valid UTF-8.")
            }
            return try SubtitleTranscriptParser.parseVTT(text)
        }
    }

    /// Parses common MacWhisper / Whisper JSON transcript structures:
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
        if let array = jsonObject as? [[String: Any]] {
            rawSegments = array
        } else if let dict = jsonObject as? [String: Any],
                  let segments = dict["segments"] as? [[String: Any]] {
            rawSegments = segments
        } else {
            throw TranscriptionError.externalOutputInvalid(
                reason: "JSON output did not contain a top-level array or 'segments' array."
            )
        }

        var parsed: [TranscriptSegment] = []
        for entry in rawSegments {
            guard let rawText = entry["text"] as? String else { continue }
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let startMs = extractTimestampMs(from: entry, msKeys: ["startMs", "start_ms"], secondsKeys: ["start", "startTime"])
            let endMs = extractTimestampMs(from: entry, msKeys: ["endMs", "end_ms"], secondsKeys: ["end", "endTime"])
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
        msKeys: [String],
        secondsKeys: [String]
    ) -> Int? {
        for key in msKeys {
            if let intVal = dict[key] as? Int {
                return max(0, intVal)
            }
            if let num = dict[key] as? NSNumber {
                return max(0, num.intValue)
            }
        }
        for key in secondsKeys {
            if let doubleVal = dict[key] as? Double, doubleVal.isFinite {
                return max(0, Int((doubleVal * 1000.0).rounded()))
            }
            if let num = dict[key] as? NSNumber {
                let doubleVal = num.doubleValue
                if doubleVal.isFinite {
                    return max(0, Int((doubleVal * 1000.0).rounded()))
                }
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
    private let runner: any CommandRunner

    public init(
        id: String,
        displayName: String,
        executableURL: URL,
        modelIdentifier: String? = nil,
        outputFormat: MacWhisperOutputParser.Format = .json,
        includeSpeakers: Bool = false,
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
        self.runner = runner
    }

    #if os(macOS)
    public static func macWhisper(
        executableURL: URL = macWhisperDefaultExecutableURL,
        modelIdentifier: String? = nil,
        outputFormat: MacWhisperOutputParser.Format = .json,
        includeSpeakers: Bool = false,
        runner: any CommandRunner = ProcessCommandRunner()
    ) -> CommandLineTranscriptionEngine {
        CommandLineTranscriptionEngine(
            id: macWhisperEngineID,
            displayName: "MacWhisper",
            executableURL: executableURL,
            modelIdentifier: modelIdentifier,
            outputFormat: outputFormat,
            includeSpeakers: includeSpeakers,
            runner: runner
        )
    }
    #endif

    public func isAvailable() async -> Bool {
        await runner.isExecutableAvailable(at: executableURL)
    }

    public func buildArguments(audioURL: URL, locale: Locale?) -> [String] {
        var args = ["transcribe", "--format", outputFormat.rawValue]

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

        let arguments = buildArguments(audioURL: audioURL, locale: locale)
        let result: CommandExecutionResult
        do {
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

        let segments = try MacWhisperOutputParser.parse(data: result.stdout, format: outputFormat)
        return Transcript(
            recordingId: recordingId,
            engine: descriptor.id,
            model: modelIdentifier,
            localeIdentifier: locale?.identifier ?? "auto",
            completedAt: Date(),
            segments: segments
        )
    }
}
