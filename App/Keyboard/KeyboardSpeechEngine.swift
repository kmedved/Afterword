import AVFAudio
import Foundation
import Speech

/// In-keyboard transcription of a captured WAV with Apple's on-device `SpeechAnalyzer` /
/// `SpeechTranscriber` (iOS 26+). The keyboard is its own process with its own asset
/// reservation: a model Afterword already installed counts for the keyboard only once the keyboard
/// reserves its language and asks for it too (as upstream Hex's keyboard does), which completes
/// at once when the files are already on the iPhone. A model that would have to download for long
/// is Afterword's to fetch (`Failure.needsApp`), and the warm session takes the dictation meanwhile.
@available(iOS 26.0, *)
enum KeyboardSpeechEngine {
    /// Diagnostics (statuses and timings, never text); the keyboard points it at its log.
    nonisolated(unsafe) static var log: (String) -> Void = { _ in }
    /// How long the keyboard waits for its own asset request before handing the model to Afterword.
    static let installPatience: Duration = .seconds(12)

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
        guard SpeechTranscriber.isAvailable, let locale = await supportedLocale() else {
            log("speech: unavailable (isAvailable=\(SpeechTranscriber.isAvailable))")
            return .unavailable
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        let status = await AssetInventory.status(forModules: [transcriber])
        log("speech: readiness locale=\(locale.identifier(.bcp47)) status=\(status)")
        switch status {
        case .installed: return .installed
        case .unsupported: return .unavailable
        default: return await installForKeyboard(locale, transcriber) ? .installed : .needsApp
        }
    }

    /// Whether Apple Speech can transcribe in the keyboard now without any wait: its model is
    /// already installed for this process. Never reserves or downloads anything.
    static func isInstalledNow() async -> Bool {
        guard SpeechTranscriber.isAvailable, let locale = await supportedLocale() else { return false }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        return await AssetInventory.status(forModules: [transcriber]) == .installed
    }

    /// Reserves `locale` for the keyboard (releasing the oldest reservation at the limit) and asks
    /// for its model, waiting up to `installPatience`. Returns whether it's installed for the
    /// keyboard now.
    private static func installForKeyboard(_ locale: Locale, _ transcriber: SpeechTranscriber) async -> Bool {
        let started = ContinuousClock.now
        let key = locale.identifier(.bcp47)
        var reserved = await AssetInventory.reservedLocales
        if !reserved.contains(where: { $0.identifier(.bcp47) == key }) {
            while reserved.count >= max(1, AssetInventory.maximumReservedLocales), let oldest = reserved.first {
                reserved.removeFirst()
                _ = await AssetInventory.release(reservedLocale: oldest)
            }
            do {
                _ = try await AssetInventory.reserve(locale: locale)
            } catch {
                log("speech: reserve \(key) failed: \(error.localizedDescription)")
            }
        }
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await request.downloadAndInstall() }
                    group.addTask {
                        try await Task.sleep(for: installPatience)
                        throw CancellationError()
                    }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
            }
        } catch {
            log("speech: keyboard install of \(key) stopped after \(started.duration(to: .now)): \(error.localizedDescription)")
        }
        let status = await AssetInventory.status(forModules: [transcriber])
        log("speech: after keyboard reservation status=\(status) in \(started.duration(to: .now))")
        return status == .installed
    }

    static func supportedLocale() async -> Locale? {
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
            guard await installForKeyboard(locale, transcriber) else { throw Failure.needsApp }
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

/// The live preview's recognizer (`KeyboardLivePreview`): Apple Speech fed the capture's PCM as
/// it arrives, reporting volatile results, and only when its model is already installed for the
/// keyboard. It never reserves or downloads a model, and loads none of the keyboard's own
/// (Parakeet, Cohere Nano), which transcribe the whole recording on Done. `cancel` (Done, Cancel,
/// a memory warning, or headroom running low) lets it go at once and is never awaited; the
/// model is released with it (`modelRetention: .whileInUse`). Its text is only shown, never
/// logged or kept.
@available(iOS 26.0, *)
@MainActor
final class KeyboardLiveSpeechPreview {
    /// A result: its text, and whether it's final.
    var onResult: ((String, Bool) -> Void)?
    /// The preview stopped by itself (back to the waveform), and why.
    var onFailure: ((String) -> Void)?

    /// Chunks kept while the recognizer starts (about 4 s at 48 kHz); older ones are dropped.
    static let maxWaitingChunks = 48

    private let inputFormat: AVAudioFormat?
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var analyzerFormat: AVAudioFormat?
    private var waiting: [Data] = []
    private var tasks: [Task<Void, Never>] = []
    private var isCancelled = false

    init(sampleRate: Double) {
        inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)
    }

    func start() {
        let task = Task { [weak self] in
            guard SpeechTranscriber.isAvailable, let locale = await KeyboardSpeechEngine.supportedLocale() else {
                self?.fail("apple speech unavailable")
                return
            }
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: []
            )
            // Only a model already installed for the keyboard: nothing is reserved or downloaded.
            guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
                self?.fail("apple speech not installed")
                return
            }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                self?.fail("no audio format")
                return
            }
            guard let self, !self.isCancelled else { return }
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(256))
            let analyzer = SpeechAnalyzer(
                modules: [transcriber],
                options: SpeechAnalyzer.Options(priority: .utility, modelRetention: .whileInUse)
            )
            self.analyzer = analyzer
            self.continuation = continuation
            self.analyzerFormat = format
            if let input = self.inputFormat, input != format {
                self.converter = AVAudioConverter(from: input, to: format)
            }
            let results = Task { [weak self] in
                do {
                    for try await result in transcriber.results {
                        guard let self, !self.isCancelled else { return }
                        self.onResult?(String(result.text.characters), result.isFinal)
                    }
                } catch {
                    guard let self, !self.isCancelled else { return }
                    self.fail("recognizer stopped")
                }
            }
            self.tasks.append(results)
            do {
                try await analyzer.start(inputSequence: stream)
            } catch {
                self.fail("didn't start")
                return
            }
            guard !self.isCancelled else { return }
            let waiting = self.waiting
            self.waiting = []
            waiting.forEach { self.feed($0) }
        }
        tasks.append(task)
    }

    /// The capture's next PCM chunk (16-bit mono at the capture's rate).
    func append(_ data: Data) {
        guard !isCancelled else { return }
        guard continuation != nil else {
            waiting.append(data)
            if waiting.count > Self.maxWaitingChunks { waiting.removeFirst(waiting.count - Self.maxWaitingChunks) }
            return
        }
        feed(data)
    }

    /// Lets the recognizer go now; never waited for.
    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        waiting = []
        continuation?.finish()
        continuation = nil
        tasks.forEach { $0.cancel() }
        tasks = []
        if let analyzer {
            Task { await analyzer.cancelAndFinishNow() }
        }
        analyzer = nil
        converter = nil
    }

    private func fail(_ reason: String) {
        guard !isCancelled else { return }
        cancel()
        onFailure?(reason)
    }

    private func feed(_ data: Data) {
        guard let continuation, let inputFormat, let analyzerFormat else { return }
        let frames = data.count / 2
        guard frames > 0, let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frames)) else { return }
        input.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, let target = input.int16ChannelData?[0] else { return }
            memcpy(target, base, frames * 2)
        }
        guard let converter else {
            continuation.yield(AnalyzerInput(buffer: input))
            return
        }
        let ratio = analyzerFormat.sampleRate / max(1, inputFormat.sampleRate)
        let capacity = AVAudioFrameCount((Double(frames) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: analyzerFormat, frameCapacity: capacity) else { return }
        var provided = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return input
        }
        guard error == nil, status != .error, output.frameLength > 0 else { return }
        continuation.yield(AnalyzerInput(buffer: output))
    }
}
