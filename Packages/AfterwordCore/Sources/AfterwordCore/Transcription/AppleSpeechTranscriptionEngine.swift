import Foundation

#if canImport(Speech) && canImport(AVFAudio) && canImport(CoreMedia) && !os(watchOS)
import Speech
import AVFAudio
import CoreMedia

@available(macOS 26.0, iOS 26.0, *)
public struct AppleSpeechTranscriptionEngine: TranscriptionEngine, Sendable {
    public static let engineID = "apple-speech"

    public let automaticallyDownloadsModel: Bool
    /// Words the recognizer should favor (the personal dictionary's terms), passed as the
    /// analyzer's general contextual strings.
    public let contextualStrings: [String]

    public init(automaticallyDownloadsModel: Bool = true, contextualStrings: [String] = []) {
        self.automaticallyDownloadsModel = automaticallyDownloadsModel
        self.contextualStrings = contextualStrings
    }

    public var descriptor: TranscriptionEngineDescriptor {
        TranscriptionEngineDescriptor(
            id: Self.engineID,
            displayName: "Apple Speech",
            kind: .appleSpeech,
            supportsOffline: true,
            supportsAutomaticLanguageDetection: false
        )
    }

    public func isAvailable() async -> Bool {
        SpeechTranscriber.isAvailable
    }

    /// Whether the speech model for a locale is on the device, checked before anything records.
    public enum ModelReadiness: Equatable, Sendable {
        case installed
        /// Not installed yet; an install was started (`installIfNeeded`) or is already running.
        case installing
        case unsupportedLocale
        case unavailable
    }

    /// Checks the model for `locale` (default: the current locale) and, when it's missing and
    /// `installIfNeeded`, starts installing it in the background without waiting for it.
    public static func modelReadiness(locale: Locale? = nil, installIfNeeded: Bool) async -> ModelReadiness {
        guard SpeechTranscriber.isAvailable else { return .unavailable }
        let requested = locale ?? Locale.current
        guard let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            return .unsupportedLocale
        }
        let transcriber = SpeechTranscriber(locale: resolved, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            return .installed
        case .unsupported:
            return .unsupportedLocale
        case .supported, .downloading:
            if installIfNeeded {
                Task.detached(priority: .utility) {
                    if let request = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                        try? await request.downloadAndInstall()
                    }
                }
            }
            return .installing
        @unknown default:
            return .installed
        }
    }

    public func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?
    ) async throws -> Transcript {
        guard SpeechTranscriber.isAvailable else {
            throw TranscriptionError.engineUnavailable(
                reason: "Apple SpeechTranscriber is unavailable on this device."
            )
        }

        let requestedLocale = locale ?? Locale.current
        guard let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) else {
            throw TranscriptionError.unsupportedLocale(requestedLocale.identifier)
        }

        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )

        let status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .unsupported:
            throw TranscriptionError.unsupportedLocale(resolvedLocale.identifier)
        case .supported, .downloading:
            guard automaticallyDownloadsModel else {
                throw TranscriptionError.modelNotInstalled(localeIdentifier: resolvedLocale.identifier)
            }
            do {
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await request.downloadAndInstall()
                }
            } catch {
                if error is CancellationError || Task.isCancelled {
                    throw TranscriptionError.cancelled
                }
                // Typically offline: report the missing language model instead of a raw networking error.
                throw TranscriptionError.modelNotInstalled(localeIdentifier: resolvedLocale.identifier)
            }
        case .installed:
            break
        @unknown default:
            break
        }

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: audioURL)
        } catch {
            throw TranscriptionError.unreadableAudio(reason: error.localizedDescription)
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try? await analyzer.setContext(context)
        }

        let collectTask = Task<[TimedTextPiece], Error> {
            var collected: [TimedTextPiece] = []
            for try await result in transcriber.results {
                guard result.isFinal else { continue }
                let pieces = Self.extractTimedPieces(from: result)
                collected.append(contentsOf: pieces)
            }
            return collected
        }

        // Task cancellation must stop the analyzer itself; `analyzeSequence` doesn't observe it on its own.
        let pieces: [TimedTextPiece]
        do {
            pieces = try await withTaskCancellationHandler {
                if let lastSampleTime = try await analyzer.analyzeSequence(from: audioFile) {
                    try await analyzer.finalizeAndFinish(through: lastSampleTime)
                } else {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                }
                return try await collectTask.value
            } onCancel: {
                collectTask.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            collectTask.cancel()
            if error is CancellationError || Task.isCancelled {
                throw TranscriptionError.cancelled
            }
            throw TranscriptionError.failed(reason: error.localizedDescription)
        }
        if Task.isCancelled {
            throw TranscriptionError.cancelled
        }

        let segments = TranscriptSegmentBuilder.buildSegments(from: pieces)
        return Transcript(
            recordingId: recordingId,
            engine: Self.engineID,
            localeIdentifier: resolvedLocale.identifier,
            completedAt: Date(),
            segments: segments
        )
    }

    private static func extractTimedPieces(from result: SpeechTranscriber.Result) -> [TimedTextPiece] {
        var pieces: [TimedTextPiece] = []
        let attributed = result.text

        for run in attributed.runs {
            let text = String(attributed[run.range].characters)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }

            let range = run.audioTimeRange ?? result.range
            let startMs = cmTimeToMs(range.start)
            let endMs = max(startMs, cmTimeToMs(CMTimeRangeGetEnd(range)))
            pieces.append(TimedTextPiece(startMs: startMs, endMs: endMs, text: text))
        }

        if pieces.isEmpty {
            let fallbackText = String(attributed.characters)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !fallbackText.isEmpty {
                let startMs = cmTimeToMs(result.range.start)
                let endMs = max(startMs, cmTimeToMs(CMTimeRangeGetEnd(result.range)))
                pieces.append(TimedTextPiece(startMs: startMs, endMs: endMs, text: fallbackText))
            }
        }

        return pieces
    }

    private static func cmTimeToMs(_ time: CMTime) -> Int {
        guard time.isValid && !time.isIndefinite else { return 0 }
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite && seconds > 0 else { return 0 }
        return Int((seconds * 1000.0).rounded())
    }
}
#endif
