import AVFAudio
import Foundation
import Speech

/// In-keyboard transcription of a captured WAV with Apple's on-device `SpeechAnalyzer` /
/// `SpeechTranscriber` (iOS 26+). The keyboard never downloads speech assets itself: when the
/// language's model isn't installed it asks Afterword to (`Failure.needsApp`), and the
/// containing app's warm session takes the dictation meanwhile.
@available(iOS 26.0, *)
enum KeyboardSpeechEngine {
    enum Failure: Error, Equatable {
        /// Apple Speech isn't available on this device.
        case unavailable
        /// The language's on-device model must be downloaded by Afterword first.
        case needsApp
        /// Nothing was heard.
        case empty
        case failed(String)
    }

    enum Readiness: Equatable {
        case installed
        /// Afterword must download the language's model first.
        case needsApp
        case unavailable
    }

    /// Whether the keyboard can transcribe right now, checked when it appears so a dictation
    /// that couldn't be transcribed here goes to Afterword before anything is recorded.
    static func readiness() async -> Readiness {
        guard SpeechTranscriber.isAvailable, let locale = await supportedLocale() else { return .unavailable }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return .installed
        case .unsupported: return .unavailable
        default: return .needsApp
        }
    }

    private static func supportedLocale() async -> Locale? {
        let requested = Locale.current.language.languageCode?.identifier == "en" ? Locale.current : Locale(identifier: "en-US")
        return await SpeechTranscriber.supportedLocale(equivalentTo: requested)
    }

    /// Transcribes `url` (a temporary WAV) and returns its raw text. Biased toward `hints`
    /// (the personal dictionary), best effort. The model is released as soon as the analyzer
    /// finishes (`modelRetention: .whileInUse`), so it doesn't stay in keyboard memory.
    static func transcribe(_ url: URL, hints: [String]) async throws -> String {
        guard SpeechTranscriber.isAvailable else { throw Failure.unavailable }
        guard let locale = await supportedLocale() else { throw Failure.unavailable }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: []
        )
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed:
            break
        case .unsupported:
            throw Failure.unavailable
        default:
            throw Failure.needsApp
        }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw Failure.failed(error.localizedDescription)
        }
        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .whileInUse)
        )
        if !hints.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = hints
            try? await analyzer.setContext(context)
        }

        let collect = Task<String, Error> {
            var text = ""
            for try await result in transcriber.results where result.isFinal {
                text += String(result.text.characters)
            }
            return text
        }
        // Cancelling the dictation (Cancel, or a new one) stops the analyzer itself;
        // `analyzeSequence` doesn't observe task cancellation on its own.
        let text: String
        do {
            text = try await withTaskCancellationHandler {
                if let last = try await analyzer.analyzeSequence(from: file) {
                    try await analyzer.finalizeAndFinish(through: last)
                } else {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                }
                return try await collect.value.trimmingCharacters(in: .whitespacesAndNewlines)
            } onCancel: {
                collect.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            collect.cancel()
            if Task.isCancelled { throw CancellationError() }
            throw Failure.failed(error.localizedDescription)
        }
        guard !text.isEmpty else { throw Failure.empty }
        return text
    }
}
