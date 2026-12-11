#if os(macOS)
import AfterwordCore
import Foundation
import os

/// Opt-in live transcription while recording on Mac.
///
/// Runs `LiveTranscriptionSession` in parallel with `AudioCaptureService`'s crash-safe ADTS `.aac`
/// writer (never touching the archive). Supports Metal 4 `Cohere 2.0 (2B)` (`20.0 s` cap),
/// `Cohere 2.0 Nano` (`15.0 s` cap keeping Core ML inside its fast 5 s / 15 s ANE shapes), and
/// installed Parakeet ANE models (`20.0 s` cap), while skipping slow 8-bit Core ML 2B fallback for
/// live `0.3 s` partials. If no fast local live model is installed on disk, stays idle with a
/// non-blocking status notice and lets normal post-recording transcription run.
@MainActor
final class MacLiveRecordingTranscriber: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var engineLabel: String?
    @Published private(set) var committedText: String = ""
    @Published private(set) var partialText: String = ""
    @Published private(set) var statusNote: String?

    private let cohereStore: CohereModelStore
    private let parakeetStore: ParakeetModelStore
    private let log: AppLog

    private var activeEngineID: String?
    private var activeModelVariant: String?
    private var activeLocale: Locale?
    private var committedSegments: [String] = []
    private var session: LiveTranscriptionSession?
    private var pcmContinuation: AsyncStream<[Float]>.Continuation?
    private var pumpTask: Task<Void, Never>?

    init(cohereModelsRootURL: URL, parakeetModelsRootURL: URL, log: AppLog) {
        self.cohereStore = CohereModelStore(modelsRootURL: cohereModelsRootURL, quantizedUpgrade: CohereModelStore.appDefaultPolicy, log: log)
        self.parakeetStore = ParakeetModelStore(modelsRootURL: parakeetModelsRootURL, log: log)
        self.log = log
    }

    var combinedPreviewText: String {
        LiveTranscriptionSession.joinSegments(committedSegments + (partialText.isEmpty ? [] : [partialText]))
    }

    /// Starts a live transcription session and returns a non-blocking 16 kHz PCM sink for
    /// `AudioCaptureService.livePCMObserver`, or `nil` if no fast local live model is installed.
    func startIfAvailable(
        preferredEngineID: String,
        cohereVariant: String = CohereModelCatalog.recommendedMacDefault,
        parakeetVariant: String,
        locale: Locale?
    ) -> (@Sendable ([Float]) -> Void)? {
        cancel()

        // Pick an installed fast local model without downloading mid-recording.
        var cohereBackends: [String: CohereRuntimeBackend] = [:]
        if let twoBBackend = cohereStore.installedBackend(for: CohereModelCatalog.cohere2BID) {
            cohereBackends[CohereModelCatalog.cohere2BID] = twoBBackend
        }
        if let nanoBackend = cohereStore.installedBackend(for: CohereModelCatalog.cohereNanoID) {
            cohereBackends[CohereModelCatalog.cohereNanoID] = nanoBackend
        }
        let parakeetInstalled = parakeetStore.isInstalledForDictation(variant: parakeetVariant)

        guard let selected = MacLiveRecordingModel.select(
            preferredEngineID: preferredEngineID,
            preferredCohereVariant: cohereVariant,
            parakeetVariant: parakeetVariant,
            locale: locale,
            cohereBackends: cohereBackends,
            parakeetInstalled: parakeetInstalled
        ) else {
            if cohereBackends[CohereModelCatalog.cohere2BID] == .coreML {
                statusNote = "Live preview requires Cohere 2.0 (Metal 4), Cohere 2.0 Nano, or a Parakeet model in Settings → Transcription."
            } else {
                statusNote = "Download Cohere 2.0, Cohere 2.0 Nano, or a Parakeet model in Settings → Transcription for live preview."
            }
            return nil
        }

        statusNote = nil
        committedSegments = []
        committedText = ""
        partialText = ""
        activeLocale = locale
        activeEngineID = selected.engineID
        activeModelVariant = selected.modelVariant
        engineLabel = selected.engineLabel

        let config = selected.sessionConfiguration
        let decoder: LiveTranscriptionSession.Decoder

        switch selected {
        case .cohere2B, .cohereNano:
            let store = cohereStore
            let variant = selected.modelVariant
            decoder = { samples, includeTiming in
                let result = try await store.transcribeDictationWindow(
                    samples: samples,
                    locale: locale,
                    variant: variant,
                    includeTiming: includeTiming
                )
                return LiveTranscriptionDecodeResult(text: result.text, words: result.words)
            }
        case .parakeet(let variant):
            let store = parakeetStore
            decoder = { samples, includeTiming in
                if includeTiming {
                    let decoded = try await store.transcribeDictationSamplesWithTimings(
                        samples,
                        locale: locale,
                        variant: variant,
                        compute: .cpuDecoder
                    )
                    let words: [TimedTextPiece] = decoded.tokenTimings.map { tok in
                        TimedTextPiece(
                            startMs: Int((tok.startTime * 1_000.0).rounded()),
                            endMs: Int((tok.endTime * 1_000.0).rounded()),
                            text: tok.token
                        )
                    }
                    return LiveTranscriptionDecodeResult(text: decoded.text, words: words)
                } else {
                    let text = try await store.transcribeDictationSamples(
                        samples,
                        locale: locale,
                        variant: variant,
                        compute: .cpuDecoder
                    )
                    return LiveTranscriptionDecodeResult(text: text, words: [])
                }
            }
        }

        let liveSession = LiveTranscriptionSession(configuration: config, decoder: decoder) { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                switch event {
                case .partial(let text, _):
                    self.partialText = text
                case .final(let text, _, _, _):
                    if !text.isEmpty {
                        self.committedSegments.append(text)
                        self.committedText = LiveTranscriptionSession.joinSegments(self.committedSegments)
                    }
                    self.partialText = ""
                }
            }
        }
        self.session = liveSession

        // Coalesced queue: natural backpressure so slow ticks skip straight to latest audio.
        let (stream, continuation) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(64))
        self.pcmContinuation = continuation
        self.isActive = true

        let log = self.log
        pumpTask = Task.detached(priority: .utility) {
            for await chunk in stream {
                if Task.isCancelled { break }
                do {
                    try await liveSession.append(samples: chunk)
                } catch {
                    log.warning("Live recording transcription chunk failed: \(error.localizedDescription)")
                }
            }
        }

        return { samples in
            continuation.yield(samples)
        }
    }

    /// Drains any buffered audio, commits the final open utterance, and builds a ready-to-save
    /// `Transcript` (or `nil` if no speech was detected).
    func finishAndBuildTranscript(recordingID: UUID) async -> Transcript? {
        guard isActive, let liveSession = session, let engineID = activeEngineID else {
            cancel()
            return nil
        }
        let variant = activeModelVariant
        let localeID = activeLocale?.identifier ?? "auto"

        pcmContinuation?.finish()
        pcmContinuation = nil
        if let pumpTask {
            await pumpTask.value
            self.pumpTask = nil
        }

        var transcript: Transcript?
        do {
            let summary = try await liveSession.finish()
            if !summary.segments.isEmpty {
                transcript = Transcript(
                    recordingId: recordingID,
                    engine: engineID,
                    model: variant,
                    localeIdentifier: localeID,
                    completedAt: Date(),
                    segments: summary.segments
                )
            }
        } catch {
            log.warning("Live recording transcription finish failed: \(error.localizedDescription)")
        }

        self.session = nil
        self.isActive = false
        self.partialText = ""
        self.activeEngineID = nil
        self.activeModelVariant = nil
        self.activeLocale = nil
        await cohereStore.unloadDictationModel()
        _ = await parakeetStore.unloadDictationModel()
        return transcript
    }

    func cancel() {
        pcmContinuation?.finish()
        pcmContinuation = nil
        pumpTask?.cancel()
        pumpTask = nil
        session = nil
        isActive = false
        engineLabel = nil
        committedSegments = []
        committedText = ""
        partialText = ""
        activeEngineID = nil
        activeModelVariant = nil
        activeLocale = nil
    }
}
#endif
