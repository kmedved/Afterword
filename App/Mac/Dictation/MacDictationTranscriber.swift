#if os(macOS)
import AfterwordCore
import AVFoundation
import Foundation
import os
import Speech

// CONTRACT (v2.1 Mac push-to-talk). Owner: Audio agent. API is frozen.

/// What one recognition session is primed with. `contextualStrings` are the personal dictionary's
/// terms (Apple Speech contextual strings); `boostingTerms` includes pinned project symbols
/// under their own separate budget for FluidAudio CTC `VocabularyBoostingSession`.
struct MacDictationRecognitionContext: Sendable, Equatable {
    var locale: Locale?
    var contextualStrings: [String]
    var boostingTerms: [String] = []
    var vocabularyBoostingEnabled: Bool = false
}

struct MacDictationTranscription: Sendable, Equatable {
    var rawText: String
    var engineID: String
    /// Parakeet variant, or nil for Apple Speech.
    var model: String?
    /// Audio the engine received (excludes muted time).
    var audioDurationMs: Int
    /// `finish()` → text, in ms (the ASR share of release-to-insert).
    var finishMs: Int
}

/// One dictation's recognition, fed while the user speaks. The on-device models keep
/// preview audio separate from the complete windows used to produce the inserted text.
protocol MacDictationRecognitionSession: MacDictationSampleSink {
    /// Live partial text, if the engine produces it.
    var partials: AsyncStream<String>? { get }
    func finish() async throws -> MacDictationTranscription
    func cancel()
}

/// Mac dictation's dedicated, permanently warm speech engine. It has its own Parakeet
/// `ParakeetModelStore` (its own `AsrManager`), so dictation never waits behind the library's
/// transcription queue. It never downloads models (Settings → Transcription does); a missing
/// model is an error, never a silent switch to another engine.
actor MacDictationTranscriber {
    enum TranscriberError: LocalizedError, Equatable {
        case modelNotInstalled(String)
        case appleSpeechUnavailable
        case appleSpeechModelInstalling(String)
        case unsupportedLocale(String)
        /// Settings is removing this Parakeet variant's files.
        case modelBeingRemoved(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .modelNotInstalled(let variant):
                let name = ParakeetModelCatalog.preset(for: variant)?.displayName
                    ?? CohereModelCatalog.preset(for: variant)?.displayName
                    ?? variant
                return "Download the \(name) model in Settings → Transcription"
            case .modelBeingRemoved(let variant):
                let engineChoice: MacDictationEngineChoice = switch variant {
                case CohereModelCatalog.cohere2BID: .cohere2B
                case CohereModelCatalog.cohereNanoID: .cohereNano
                default: .parakeet
                }
                return "\(MacDictationTranscriber.displayName(engineChoice, variant)) is being removed in Settings → Transcription"
            case .appleSpeechUnavailable: return "Apple Speech isn't available on this Mac"
            case .appleSpeechModelInstalling(let locale): return "Apple Speech is still installing \(locale)"
            case .unsupportedLocale(let locale): return "\(locale) isn't supported by this engine"
            case .failed(let reason): return reason
            }
        }
    }

    private enum EngineState {
        case notLoaded
        case loading(String)
        case ready(String)
        case installing(String, String)
        case failed(String, String)
    }

    private let log: AppLog
    private let parakeetStore: ParakeetModelStore
    private let cohereStore: CohereModelStore
    private let vocabularyBooster: MacVocabularyBooster?
    /// Where the dedicated Parakeet model runs (see `ParakeetDictationCompute`).
    private let compute: ParakeetDictationCompute
    private let decodeGate = MacDictationDecodeGate()
    /// Live sessions' holds on Parakeet/Cohere variants, and variants fenced off for removal.
    private let ledger = MacDictationModelLedger()
    private var engineState: EngineState = .notLoaded
    /// Bumped by every warm-up/unload so a slow, superseded load can't overwrite newer state.
    private var stateGeneration = 0
    /// Apple Speech's resolved locale for the requested identifier ("" = system), once installed.
    private var appleSpeechReady: (requested: String, resolved: Locale)?
    /// Tracked here (not asked of the store) so `beginSession` never waits on a store that is
    /// busy loading CoreML models.
    private var parakeetLoaded: String?
    private var parakeetLoad: (variant: String, task: Task<Void, Error>)?
    private var cohereLoaded: (variant: String, backend: CohereRuntimeBackend)?
    private var cohereLoad: (variant: String, backend: CohereRuntimeBackend, task: Task<CohereRuntimeBackend, Error>)?
    private var lastCohereWakeAt: ContinuousClock.Instant?

    init(
        parakeetModelsRootURL: URL,
        cohereModelsRootURL: URL? = nil,
        vocabularyBooster: MacVocabularyBooster? = nil,
        cohereQuantizedUpgrade: CohereModelStore.QuantizedUpgradePolicy = CohereModelStore.appDefaultPolicy,
        log: AppLog
    ) {
        self.log = log
        self.parakeetStore = ParakeetModelStore(modelsRootURL: parakeetModelsRootURL, log: log)
        let resolvedCohereRoot = cohereModelsRootURL
            ?? parakeetModelsRootURL.deletingLastPathComponent().appendingPathComponent("Cohere", isDirectory: true)
        self.cohereStore = CohereModelStore(modelsRootURL: resolvedCohereRoot, quantizedUpgrade: cohereQuantizedUpgrade, log: log)
        self.vocabularyBooster = vocabularyBooster
        var compute = Self.defaultCompute
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["AFTERWORD_DICTATION_COMPUTE"]
            .flatMap(ParakeetDictationCompute.init(rawValue:)) {
            compute = override
        }
        #endif
        self.compute = compute
    }

    /// Encoder on the Neural Engine, per-token decoder and joint on the CPU. Same text as the
    /// library's all-ANE placement and as fast idle, but the decoder's many small steps no longer
    /// queue behind a library job's encoder passes: with a library Parakeet transcription
    /// saturating the Neural Engine, Parakeet TDT v3's 28 s p95 finish fell from 588 to 183 ms.
    /// (GPU-encoder placements did slightly better under that load but take 3-5 s to load on
    /// every launch and change numerics.)
    static let defaultCompute: ParakeetDictationCompute = .cpuDecoder

    func installedParakeetVariants() async -> Set<String> {
        parakeetStore.installedVariantsForDictation()
    }

    func installedCohereVariants() async -> Set<String> {
        await cohereStore.installedVariants()
    }

    func installedCohereBackends() async -> [String: CohereRuntimeBackend] {
        await cohereStore.installedBackends()
    }

    /// Resolves `.automatic` to the best locally installed engine on this Mac; explicit choices stay strict.
    func resolveEngine(
        _ engine: MacDictationEngineChoice,
        parakeetVariant: String
    ) async -> (engine: MacDictationEngineChoice, parakeetVariant: String) {
        guard engine == .automatic else { return (engine, parakeetVariant) }
        let installedCohere = await cohereStore.installedVariants()
        let installedParakeet = await parakeetStore.installedVariants()
        let appleSupported: Bool = {
            if #available(macOS 26.0, *) { return SpeechTranscriber.isAvailable }
            return false
        }()
        return engine.resolved(
            installedCohereVariants: installedCohere,
            installedParakeetVariants: installedParakeet,
            preferredParakeetVariant: parakeetVariant,
            supportsAppleSpeech: appleSupported,
            chip: MacChipClass.current
        )
    }

    /// Loads the engine now so the first dictation is fast (Parakeet / Cohere: dedicated
    /// model store; Apple Speech: checks the locale model and starts its install if missing).
    func warmUp(engine: MacDictationEngineChoice, parakeetVariant: String, locale: Locale?) async throws {
        stateGeneration += 1
        let generation = stateGeneration
        let resolved = await resolveEngine(engine, parakeetVariant: parakeetVariant)
        switch resolved.engine {
        case .automatic:
            try await warmUpAppleSpeech(locale: locale, generation: generation)
        case .parakeet:
            try await warmUpParakeet(variant: resolved.parakeetVariant, locale: locale, generation: generation)
        case .cohere2B:
            try await warmUpCohere(choice: .cohere2B, variant: CohereModelCatalog.cohere2BID, locale: locale, generation: generation)
        case .cohereNano:
            try await warmUpCohere(choice: .cohereNano, variant: CohereModelCatalog.cohereNanoID, locale: locale, generation: generation)
        case .appleSpeech:
            try await warmUpAppleSpeech(locale: locale, generation: generation)
        }
    }

    /// Display string for Settings/HUD, e.g. "Fluid Speech Pro · ready".
    func status() -> String {
        switch engineState {
        case .notLoaded: "Not loaded"
        case .loading(let name): "\(name) · loading…"
        case .ready(let name): "\(name) · ready"
        case .installing(let name, let locale): "\(name) · installing \(locale)"
        case .failed(let name, let reason): "\(name) · \(reason)"
        }
    }

    /// Starts a session for one dictation. Must return quickly (the user is already speaking;
    /// audio that arrives before it returns is buffered by the controller's sink).
    func beginSession(
        engine: MacDictationEngineChoice,
        parakeetVariant: String,
        context: MacDictationRecognitionContext
    ) async throws -> any MacDictationRecognitionSession {
        let resolved = await resolveEngine(engine, parakeetVariant: parakeetVariant)
        let activeEngine = resolved.engine
        let activeParakeetVariant = resolved.parakeetVariant
        switch activeEngine {
        case .automatic:
            throw TranscriberError.appleSpeechUnavailable
        case .parakeet:
            let variant = activeParakeetVariant
            let locale = context.locale
            guard ParakeetModelCatalog.supportsLocale(locale, for: variant) else {
                throw TranscriberError.unsupportedLocale(locale?.identifier ?? "unknown")
            }
            // The session holds `variant` until it finishes or is cancelled, so Settings can't
            // remove it between windows (no new hold while a removal is fenced).
            ledger.liftFenceIfSettled(variant, isInstalled: { parakeetStore.isInstalledForDictation(variant: variant) })
            guard ledger.hold(variant) else {
                throw TranscriberError.modelBeingRemoved(variant)
            }
            let ledger = ledger
            if parakeetLoaded != variant, parakeetLoad?.variant != variant {
                guard parakeetStore.isInstalledForDictation(variant: variant) else {
                    ledger.release(variant)
                    engineState = .failed(Self.displayName(.parakeet, variant), "not downloaded")
                    throw TranscriberError.modelNotInstalled(variant)
                }
                // Not loaded yet (first press, or after a switch): load in the background; the
                // first window decode waits for it.
                _ = parakeetLoadTask(for: variant)
                Task { try? await self.warmUp(engine: .parakeet, parakeetVariant: variant, locale: locale) }
            }
            let store = parakeetStore
            let gate = decodeGate
            let compute = compute
            let booster = context.vocabularyBoostingEnabled && !context.boostingTerms.isEmpty ? vocabularyBooster : nil
            let boostingTerms = context.boostingTerms
            let parakeetDecode: @Sendable ([Float]) async throws -> String = { samples in
                do {
                    return try await gate.run {
                        if let booster, booster.isInstalled() {
                            let decoded = try await store.transcribeDictationSamplesWithTimings(
                                samples,
                                locale: locale,
                                variant: variant,
                                compute: compute
                            )
                            return await booster.rescoreIfApplicable(
                                text: decoded.text,
                                tokenTimings: decoded.tokenTimings,
                                audioSamples: samples,
                                terms: boostingTerms
                            )
                        }
                        return try await store.transcribeDictationSamples(samples, locale: locale, variant: variant, compute: compute)
                    }
                } catch {
                    throw Self.mapError(error)
                }
            }
            var configuration = WhisperUtteranceDecoder.Configuration.parakeet
            configuration.minimumClipSamples = ParakeetModelStore.dictationMinimumSamples
            return MacWholeUtteranceDictationSession(
                engineID: ParakeetModelCatalog.engineID,
                variant: variant,
                configuration: configuration,
                previewConfiguration: .init(partialCadenceSeconds: 0.8, maxSegmentSeconds: 15, emitTimingsOnFinalCommit: false),
                previewDecode: { samples, includeTiming in
                    guard samples.count >= ParakeetModelStore.dictationMinimumSamples else {
                        return LiveTranscriptionDecodeResult(text: "")
                    }
                    return try await gate.tryRunIfIdle {
                        let output = try await store.transcribeDictationSamplesWithTimings(
                            samples, locale: locale, variant: variant, compute: compute
                        )
                        let words = includeTiming ? output.tokenTimings.map {
                            TimedTextPiece(
                                startMs: Int(($0.startTime * 1_000).rounded()),
                                endMs: Int(($0.endTime * 1_000).rounded()),
                                text: $0.token
                            )
                        } : []
                        return LiveTranscriptionDecodeResult(text: output.text, words: words)
                    } ?? LiveTranscriptionDecodeResult(text: "")
                },
                onEnd: { ledger.release(variant) },
                decode: parakeetDecode
            )
        case .cohere2B, .cohereNano:
            let variant = activeEngine.cohereVariantID ?? CohereModelCatalog.cohereNanoID
            let locale = context.locale
            guard CohereModelCatalog.supportsLocale(locale) else {
                throw TranscriberError.unsupportedLocale(locale?.identifier ?? "unknown")
            }
            ledger.liftFenceIfSettled(variant, isInstalled: { cohereStore.isInstalled(variant: variant) })
            guard ledger.hold(variant) else {
                throw TranscriberError.modelBeingRemoved(variant)
            }
            let ledger = ledger
            if cohereLoaded?.variant != variant, cohereLoad?.variant != variant {
                guard let targetBackend = await cohereStore.preferredBackend(for: variant) else {
                    ledger.release(variant)
                    engineState = .failed(Self.displayName(activeEngine, variant), "not downloaded")
                    throw TranscriberError.modelNotInstalled(variant)
                }
                _ = cohereLoadTask(for: variant, backend: targetBackend)
                Task { try? await self.warmUp(engine: activeEngine, parakeetVariant: activeParakeetVariant, locale: locale) }
            }
            let store = cohereStore
            let gate = decodeGate
            // Lightweight coalesced GPU clock wake (~0.3 ms mel pass) when Metal 4 is loaded;
            // skips if already woken within 1 s or if the decode gate is busy.
            if cohereLoaded?.variant == variant, cohereLoaded?.backend == .metal4 {
                let now = ContinuousClock.now
                let shouldWake = lastCohereWakeAt.map { (now - $0) >= .seconds(1) } ?? true
                if shouldWake {
                    lastCohereWakeAt = now
                    Task.detached(priority: .userInitiated) {
                        await gate.tryRunIfIdle {
                            await store.wakeDictationGPU(variant: variant)
                        }
                    }
                }
            }
            return MacWholeUtteranceDictationSession(
                engineID: CohereModelCatalog.engineID,
                variant: variant,
                configuration: .cohere,
                previewConfiguration: activeEngine.cohereLiveDictationConfiguration ?? .cohereNanoDictation,
                previewDecode: { samples, includeTiming in
                    try await gate.tryRunIfIdle {
                        let out = try await store.transcribeDictationWindow(
                            samples: samples, locale: locale, variant: variant, includeTiming: includeTiming
                        )
                        return LiveTranscriptionDecodeResult(text: out.text, words: out.words)
                    } ?? LiveTranscriptionDecodeResult(text: "")
                },
                onEnd: { ledger.release(variant) }
            ) { samples in
                do {
                    return try await gate.run {
                        try await store.transcribeDictationWindow(
                            samples: samples, locale: locale, variant: variant, includeTiming: false
                        ).text
                    }
                } catch {
                    throw Self.mapError(error)
                }
            }
        case .appleSpeech:
            let resolved: Locale
            if let ready = appleSpeechReady, ready.requested == Self.localeKey(context.locale) {
                resolved = ready.resolved
            } else {
                resolved = try await resolveAppleSpeechLocale(context.locale)
            }
            return MacAppleSpeechDictationSession(locale: resolved, contextualStrings: context.contextualStrings)
        }
    }

    /// Settings wants to delete `variant`'s files. Returns false (refuse; nothing unloaded) while a
    /// live dictation session holds the model (from `beginSession` until its `finish` returns or
    /// `cancel` is called); otherwise fences the variant (no new session, warm-up, or load can
    /// claim it until its files are gone, or for `MacDictationModelLedger.fenceLifetime` if the
    /// removal never happens), unloads it, and returns true only once it is really released. An
    /// unload that can't finish (an in-flight decode or load outlasting the timeout) returns false
    /// and lifts the fence.
    func releaseForRemoval(variant: String) async -> Bool {
        guard ledger.fence(variant) else {
            log.info("Dictation holds Parakeet '\(variant)' in a live session; not releasing it")
            return false
        }
        let wasCurrent = parakeetLoaded == variant || parakeetLoad?.variant == variant
        if parakeetLoad?.variant == variant {
            // A cancelled load never installs its model (the store checks after loading).
            parakeetLoad?.task.cancel()
            parakeetLoad = nil
        }
        if parakeetLoaded == variant {
            parakeetLoaded = nil
        }
        guard await parakeetStore.releaseDictationModel(variant: variant) else {
            ledger.unfence(variant)
            log.warning("Dictation could not release Parakeet '\(variant)' for removal")
            return false
        }
        if wasCurrent {
            stateGeneration += 1
            engineState = .notLoaded
        }
        return true
    }

    #if AFTERWORD_OWNER_BUILD
    /// Best-effort warm of Cohere 2.0 (2B) + Metal 4 GPU clocks when a remote phone/Air starts
    /// dictating (`GET /v1/ping` → `hub-transcribe.sock`). Never evicts another warm variant and
    /// skips immediately if `decodeGate` is busy.
    func warmCohere2BForHub() async {
        let variant = CohereModelCatalog.cohere2BID
        ledger.liftFenceIfSettled(variant, isInstalled: { cohereStore.isInstalled(variant: variant) })
        guard !ledger.isFenced(variant) else { return }
        if let loaded = cohereLoaded, loaded.variant != variant { return }
        let store = cohereStore
        let gate = decodeGate
        await gate.tryRunIfIdle(asWarm: true) { [weak self] in
            guard let self else { return }
            if await self.ensureCohere2BLoadedForHub() == nil {
                await self.wakeCohere2BGPUIfNeeded(store: store, variant: variant)
            }
        }
    }

    private func wakeCohere2BGPUIfNeeded(store: CohereModelStore, variant: String) async {
        guard cohereLoaded?.variant == variant, cohereLoaded?.backend == .metal4 else { return }
        let now = ContinuousClock.now
        let shouldWake = lastCohereWakeAt.map { (now - $0) >= .seconds(1) } ?? true
        guard shouldWake else { return }
        lastCohereWakeAt = now
        await store.wakeDictationGPU(variant: variant)
    }

    /// Ensures Cohere 2.0 (2B) is loaded without replacing a different warm model (e.g. Nano on Air).
    /// Returns an error message on failure, or nil when 2B is ready.
    private func ensureCohere2BLoadedForHub() async -> String? {
        let variant = CohereModelCatalog.cohere2BID
        if cohereLoaded?.variant == variant { return nil }
        if let loaded = cohereLoaded, loaded.variant != variant {
            return "another dictation model is active"
        }
        if let inflight = cohereLoad, inflight.variant != variant {
            return "another dictation model is loading"
        }
        guard let targetBackend = await cohereStore.preferredBackend(for: variant) else {
            return "Cohere 2.0 (2B) not installed"
        }
        let task = cohereLoadTask(for: variant, backend: targetBackend)
        do {
            let actualBackend = try await task.value
            if cohereLoad?.task == task {
                cohereLoad = nil
                cohereLoaded = (variant, actualBackend)
                log.info("Hub loaded Cohere '\(variant)' (\(actualBackend.displayName))")
            }
            return nil
        } catch {
            if cohereLoad?.task == task { cohereLoad = nil }
            return Self.mapError(error).localizedDescription
        }
    }

    /// Stateless Cohere 2.0 (2B) decode for a paired iPhone or Mac over Tailscale (`POST /v1/transcribe`).
    /// Acquires `decodeGate` non-blockingly BEFORE loading so a busy decode returns `busy` immediately
    /// without stalling or replacing another warm model.
    func transcribeForHub(samples: [Float], locale: Locale?) async -> HubTranscribeSocketServer.Response {
        let variant = CohereModelCatalog.cohere2BID
        guard CohereModelCatalog.supportsLocale(locale) else {
            return .error(code: "invalid", message: "locale not supported")
        }
        ledger.liftFenceIfSettled(variant, isInstalled: { cohereStore.isInstalled(variant: variant) })
        guard ledger.hold(variant) else {
            return .error(code: "unavailable", message: "Cohere 2.0 (2B) is being removed")
        }
        defer { ledger.release(variant) }

        let store = cohereStore
        let gate = decodeGate
        let audioMs = Int((Double(samples.count) / 16.0).rounded())
        guard let response = await gate.tryRunDecodeWaitingOnlyOnWarm({ [weak self] () async -> HubTranscribeSocketServer.Response in
            guard let self else {
                return .error(code: "unavailable", message: "transcriber unavailable")
            }
            if let loadError = await self.ensureCohere2BLoadedForHub() {
                return .error(code: "unavailable", message: loadError)
            }
            let started = ContinuousClock.now
            do {
                let text = try await WhisperUtteranceDecoder.decode(
                    samples: samples,
                    configuration: .cohere
                ) { slice in
                    try await store.transcribeDictationWindow(
                        samples: slice,
                        locale: locale,
                        variant: variant,
                        includeTiming: false
                    ).text
                }
                let asrMs = Self.milliseconds(ContinuousClock.now - started)
                return .ok(
                    text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                    engine: variant,
                    asrMs: asrMs,
                    audioMs: audioMs
                )
            } catch {
                return .error(code: "failed", message: Self.mapError(error).localizedDescription)
            }
        }) else {
            return .error(code: "busy", message: "hub engine busy")
        }
        return response
    }
    #endif

    func releaseCohereForRemoval(variant: String) async -> Bool {
        guard ledger.fence(variant) else {
            log.info("Dictation holds Cohere '\(variant)' in a live session; not releasing it")
            return false
        }
        let wasCurrent = cohereLoaded?.variant == variant || cohereLoad?.variant == variant
        if cohereLoad?.variant == variant {
            cohereLoad?.task.cancel()
            cohereLoad = nil
        }
        if cohereLoaded?.variant == variant {
            cohereLoaded = nil
        }
        guard await cohereStore.releaseDictationModel(variant: variant) else {
            ledger.unfence(variant)
            log.warning("Dictation could not release Cohere '\(variant)' for removal")
            return false
        }
        if wasCurrent {
            stateGeneration += 1
            engineState = .notLoaded
        }
        return true
    }

    /// Frees the model (dictation turned off, or the engine is reloading).
    func unload() async {
        stateGeneration += 1
        appleSpeechReady = nil
        engineState = .notLoaded
        await unloadParakeet()
        await unloadCohere()
        await vocabularyBooster?.unload()
    }

    // MARK: - Warm-up

    private func warmUpParakeet(variant: String, locale: Locale?, generation: Int) async throws {
        appleSpeechReady = nil
        await unloadCohere()
        let name = Self.displayName(.parakeet, variant)
        guard ParakeetModelCatalog.supportsLocale(locale, for: variant) else {
            setState(.failed(name, "language not supported"), generation)
            throw TranscriberError.unsupportedLocale(locale?.identifier ?? "unknown")
        }
        if parakeetLoaded == variant {
            setState(.ready(name), generation)
            return
        }
        ledger.liftFenceIfSettled(variant, isInstalled: { parakeetStore.isInstalledForDictation(variant: variant) })
        guard !ledger.isFenced(variant) else {
            setState(.failed(name, "being removed"), generation)
            throw TranscriberError.modelBeingRemoved(variant)
        }
        guard parakeetStore.isInstalledForDictation(variant: variant) else {
            setState(.failed(name, "not downloaded"), generation)
            throw TranscriberError.modelNotInstalled(variant)
        }
        setState(.loading(name), generation)
        let start = ContinuousClock.now
        let task = parakeetLoadTask(for: variant)
        do {
            try await task.value
        } catch {
            if parakeetLoad?.task == task { parakeetLoad = nil }
            let mapped = Self.mapError(error)
            setState(.failed(name, "couldn't load"), generation)
            log.error("Dictation could not load Parakeet '\(variant)': \(mapped.localizedDescription)")
            throw mapped
        }
        if parakeetLoad?.task == task {
            parakeetLoad = nil
            parakeetLoaded = variant
            log.info("Dictation loaded Parakeet '\(variant)' in \(Self.milliseconds(ContinuousClock.now - start)) ms")
        }
        setState(.ready(name), generation)
    }

    /// One shared load per variant (warm-up and a first press await the same one).
    private func parakeetLoadTask(for variant: String) -> Task<Void, Error> {
        if let load = parakeetLoad, load.variant == variant { return load.task }
        let store = parakeetStore
        let compute = compute
        let task = Task { try await store.loadInstalledForDictation(variant: variant, compute: compute) }
        parakeetLoad = (variant, task)
        parakeetLoaded = nil
        return task
    }

    private func unloadParakeet() async {
        parakeetLoad?.task.cancel()
        parakeetLoad = nil
        parakeetLoaded = nil
        if !(await parakeetStore.unloadDictationModel()) {
            log.warning("Dictation could not free its Parakeet model yet (in-flight work outlasted the timeout)")
        }
    }

    private func warmUpCohere(
        choice: MacDictationEngineChoice,
        variant: String,
        locale: Locale?,
        generation: Int
    ) async throws {
        appleSpeechReady = nil
        await unloadParakeet()
        let baseName = Self.displayName(choice, variant)
        let desiredBackend = await cohereStore.preferredBackend(for: variant)
        let pendingName = baseName + (desiredBackend.map { " (\($0.displayName))" } ?? "")
        guard CohereModelCatalog.supportsLocale(locale) else {
            setState(.failed(pendingName, "language not supported"), generation)
            throw TranscriberError.unsupportedLocale(locale?.identifier ?? "unknown")
        }
        if let loaded = cohereLoaded, loaded.variant == variant, loaded.backend == desiredBackend {
            setState(.ready("\(baseName) (\(loaded.backend.displayName))"), generation)
            return
        }
        ledger.liftFenceIfSettled(variant, isInstalled: { cohereStore.isInstalled(variant: variant) })
        guard !ledger.isFenced(variant) else {
            setState(.failed(pendingName, "being removed"), generation)
            throw TranscriberError.modelBeingRemoved(variant)
        }
        guard let targetBackend = desiredBackend else {
            setState(.failed(baseName, "not downloaded"), generation)
            throw TranscriberError.modelNotInstalled(variant)
        }
        // If upgrading/switching backend for an already-loaded variant (e.g. Core ML → Metal 4),
        // release the stale runner in the dictation store first so the new backend actually loads.
        if let loaded = cohereLoaded, loaded.variant == variant, loaded.backend != targetBackend {
            await unloadCohere()
        } else if let inflight = cohereLoad, inflight.variant == variant, inflight.backend != targetBackend {
            inflight.task.cancel()
            cohereLoad = nil
            await cohereStore.unloadDictationModel()
        }
        setState(.loading(pendingName), generation)
        let start = ContinuousClock.now
        let task = cohereLoadTask(for: variant, backend: targetBackend)
        let actualBackend: CohereRuntimeBackend
        do {
            actualBackend = try await task.value
        } catch {
            if cohereLoad?.task == task { cohereLoad = nil }
            let mapped = Self.mapError(error)
            setState(.failed(pendingName, "couldn't load"), generation)
            log.error("Dictation could not load Cohere '\(variant)': \(mapped.localizedDescription)")
            throw mapped
        }
        if cohereLoad?.task == task {
            cohereLoad = nil
            cohereLoaded = (variant, actualBackend)
            log.info("Dictation loaded Cohere '\(variant)' (\(actualBackend.displayName)) in \(Self.milliseconds(ContinuousClock.now - start)) ms")
        }
        setState(.ready("\(baseName) (\(actualBackend.displayName))"), generation)
    }

    private func cohereLoadTask(for variant: String, backend: CohereRuntimeBackend) -> Task<CohereRuntimeBackend, Error> {
        if let load = cohereLoad, load.variant == variant, load.backend == backend { return load.task }
        let store = cohereStore
        let task = Task { try await store.loadInstalledForDictation(variant: variant) }
        cohereLoad = (variant, backend, task)
        cohereLoaded = nil
        return task
    }

    private func unloadCohere() async {
        cohereLoad?.task.cancel()
        cohereLoad = nil
        cohereLoaded = nil
        lastCohereWakeAt = nil
        await cohereStore.unloadDictationModel()
    }

    private func warmUpAppleSpeech(locale: Locale?, generation: Int) async throws {
        let name = Self.displayName(.appleSpeech, nil)
        // Switching engines frees the Parakeet and Cohere models.
        await unloadParakeet()
        await unloadCohere()
        let resolved: Locale
        do {
            resolved = try await resolveAppleSpeechLocale(locale)
        } catch let error as TranscriberError {
            switch error {
            case .appleSpeechModelInstalling(let id): setState(.installing(name, id), generation)
            case .unsupportedLocale: setState(.failed(name, "language not supported"), generation)
            default: setState(.failed(name, "unavailable"), generation)
            }
            throw error
        }
        setState(.loading(name), generation)
        let start = ContinuousClock.now
        await MacAppleSpeechDictationSession.prewarm(locale: resolved)
        log.info("Dictation prepared Apple Speech (\(resolved.identifier)) in \(Self.milliseconds(ContinuousClock.now - start)) ms")
        setState(.ready(name), generation)
    }

    /// Checks Apple's model for `locale` (starting its install if missing) and resolves it.
    private func resolveAppleSpeechLocale(_ locale: Locale?) async throws -> Locale {
        let requested = locale ?? Locale.current
        switch await AppleSpeechTranscriptionEngine.modelReadiness(locale: requested, installIfNeeded: true) {
        case .installed:
            break
        case .installing:
            throw TranscriberError.appleSpeechModelInstalling(requested.identifier)
        case .unsupportedLocale:
            throw TranscriberError.unsupportedLocale(requested.identifier)
        case .unavailable:
            throw TranscriberError.appleSpeechUnavailable
        }
        guard let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            throw TranscriberError.unsupportedLocale(requested.identifier)
        }
        appleSpeechReady = (Self.localeKey(locale), resolved)
        return resolved
    }

    private func setState(_ state: EngineState, _ generation: Int) {
        guard generation == stateGeneration else { return }
        engineState = state
    }

    // MARK: - Helpers

    private static func localeKey(_ locale: Locale?) -> String {
        locale?.identifier ?? ""
    }

    /// "Fluid Speech Pro", "Parakeet TDT v3", "Cohere 2.0 (2B)", "Cohere 2.0 Nano", "Apple Speech".
    static func displayName(_ engine: MacDictationEngineChoice, _ variant: String?) -> String {
        switch engine {
        case .automatic:
            return "Automatic"
        case .appleSpeech:
            return "Apple Speech"
        case .cohere2B:
            return "Cohere 2.0 (2B)"
        case .cohereNano:
            return "Cohere 2.0 Nano"
        case .parakeet:
            let full = ParakeetModelCatalog.displayName(for: variant ?? "")
            if let paren = full.range(of: " (") { return String(full[..<paren.lowerBound]) }
            return full
        }
    }

    static func mapError(_ error: Error) -> Error {
        switch error {
        case is CancellationError:
            return error
        case let error as TranscriberError:
            return error
        case ParakeetDictationModelError.notInstalled(let variant):
            return TranscriberError.modelNotInstalled(variant)
        case let error as TranscriptionError:
            switch error {
            case .unsupportedLocale(let locale): return TranscriberError.unsupportedLocale(locale)
            case .cancelled: return CancellationError()
            case .failed(let reason), .engineUnavailable(let reason), .unreadableAudio(let reason):
                return TranscriberError.failed(reason)
            default: return TranscriberError.failed(String(describing: error))
            }
        default:
            return TranscriberError.failed(error.localizedDescription)
        }
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1_000 + Int(attoseconds / 1_000_000_000_000_000)
    }
}

// MARK: - Decode serialization

/// Runs dictation decodes one at a time, in arrival order, on the one dedicated `AsrManager` (a
/// cancelled session's in-flight decode finishes before the next session's starts). A decode
/// whose task was cancelled while it waited never runs: cancellation is checked again right after
/// the gate is acquired.
private actor MacDictationDecodeGate {
    private enum Holder { case idle, warm, decode }
    private var holder: Holder = .idle
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if holder != .idle {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            holder = .decode
        }
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    /// HUD previews and GPU wakes are expendable. They never enter the final-decode queue.
    @discardableResult
    func tryRunIfIdle<T: Sendable>(
        asWarm: Bool = false,
        _ operation: @Sendable () async throws -> T
    ) async rethrows -> T? {
        guard holder == .idle, !Task.isCancelled else { return nil }
        holder = asWarm ? .warm : .decode
        defer { release() }
        return try await operation()
    }

    /// Hub transcribe: returns `nil` (`503 busy`) immediately if a real decode is running or already
    /// queued, but waits if the gate is only held by an expendable warm-up (`GET /v1/ping`).
    func tryRunDecodeWaitingOnlyOnWarm<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async rethrows -> T? {
        guard !Task.isCancelled else { return nil }
        switch holder {
        case .idle:
            holder = .decode
        case .warm:
            guard waiters.isEmpty else { return nil }
            await withCheckedContinuation { waiters.append($0) }
        case .decode:
            return nil
        }
        defer { release() }
        guard !Task.isCancelled else { return nil }
        return try await operation()
    }

    private func release() {
        if waiters.isEmpty {
            holder = .idle
        } else {
            holder = .decode
            waiters.removeFirst().resume()
        }
    }
}

// MARK: - Model holds

/// Which Parakeet variants live dictation sessions hold, and which Settings has fenced off for
/// removal. Synchronous (a lock, not an actor hop) so a session's hold ends the instant it
/// finishes or is cancelled, and holding and fencing exclude each other atomically.
final class MacDictationModelLedger: Sendable {
    /// A fence outlives a removal that never happened (Settings failed to delete) by this much.
    static let fenceLifetime: Duration = .seconds(30)

    private struct State {
        var holds: [String: Int] = [:]
        var fences: [String: ContinuousClock.Instant] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    /// Holds `variant` for one session; false while it is fenced for removal.
    func hold(_ variant: String) -> Bool {
        lock.withLock { state in
            guard state.fences[variant] == nil else { return false }
            state.holds[variant, default: 0] += 1
            return true
        }
    }

    func release(_ variant: String) {
        lock.withLock { state in
            let remaining = (state.holds[variant] ?? 0) - 1
            state.holds[variant] = remaining > 0 ? remaining : nil
        }
    }

    /// Fences `variant` for removal; false (nothing fenced) while a session holds it.
    func fence(_ variant: String) -> Bool {
        lock.withLock { state in
            guard (state.holds[variant] ?? 0) == 0 else { return false }
            state.fences[variant] = .now
            return true
        }
    }

    func unfence(_ variant: String) {
        lock.withLock { _ = $0.fences.removeValue(forKey: variant) }
    }

    func isFenced(_ variant: String) -> Bool {
        lock.withLock { $0.fences[variant] != nil }
    }

    /// Lifts `variant`'s fence once its files are gone (a later download is then usable) or the
    /// fence has outlived `fenceLifetime` (the removal failed or never ran).
    func liftFenceIfSettled(_ variant: String, isInstalled: () -> Bool) {
        guard let fencedAt = lock.withLock({ $0.fences[variant] }) else { return }
        let expired = ContinuousClock.now - fencedAt >= Self.fenceLifetime
        guard expired || !isInstalled() else { return }
        lock.withLock { state in
            if state.fences[variant] == fencedAt { state.fences[variant] = nil }
        }
    }
}

// MARK: - Apple Speech

/// Apple Speech session: `SpeechAnalyzer` + `SpeechTranscriber` fed live from an
/// `AsyncStream<AnalyzerInput>` (no temporary file), each chunk converted to the analyzer's best
/// format. Volatile results feed `partials`; `finish()` finalizes and returns the final text.
final class MacAppleSpeechDictationSession: MacDictationRecognitionSession, @unchecked Sendable {
    let partials: AsyncStream<String>?
    private let partialsContinuation: AsyncStream<String>.Continuation
    private let input: AsyncStream<[Float]>.Continuation
    private let pipeline: Task<String, Error>
    private let state = OSAllocatedUnfairLock(uncheckedState: (closed: false, samples: 0))

    private static func makeSourceFormat() -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
    }

    init(locale: Locale, contextualStrings: [String]) {
        let (partials, partialsContinuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.partials = partials
        self.partialsContinuation = partialsContinuation
        let (chunks, input) = AsyncStream<[Float]>.makeStream()
        self.input = input
        pipeline = Task.detached(priority: .userInitiated) {
            try await Self.run(
                locale: locale,
                contextualStrings: contextualStrings,
                chunks: chunks,
                partials: partialsContinuation
            )
        }
    }

    deinit {
        input.finish()
        partialsContinuation.finish()
    }

    /// Loads Apple's model for `locale` ahead of the first dictation (kept for the process lifetime).
    static func prewarm(locale: Locale) async {
        let transcriber = makeTranscriber(locale: locale)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: analyzerOptions)
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: makeSourceFormat())
        try? await analyzer.prepareToAnalyze(in: format)
    }

    func append(_ samples: [Float]) {
        state.withLockUnchecked { state in
            guard !state.closed else { return }
            state.samples += samples.count
            input.yield(samples)
        }
    }

    func finish() async throws -> MacDictationTranscription {
        let start = ContinuousClock.now
        let (samples, wasClosed) = state.withLockUnchecked { state -> (Int, Bool) in
            defer { state.closed = true }
            return (state.samples, state.closed)
        }
        guard !wasClosed else { throw CancellationError() }
        input.finish()
        let text: String
        do {
            text = try await pipeline.value
        } catch {
            partialsContinuation.finish()
            throw MacDictationTranscriber.mapError(error)
        }
        partialsContinuation.finish()
        return MacDictationTranscription(
            rawText: text.trimmingCharacters(in: .whitespacesAndNewlines),
            engineID: AppleSpeechTranscriptionEngine.engineID,
            model: nil,
            audioDurationMs: Int((Double(samples) / 16.0).rounded()),
            finishMs: MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
        )
    }

    func cancel() {
        state.withLockUnchecked { $0.closed = true }
        input.finish()
        pipeline.cancel()
        partialsContinuation.finish()
    }

    private static let analyzerOptions = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)

    private static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
    }

    private static func run(
        locale: Locale,
        contextualStrings: [String],
        chunks: AsyncStream<[Float]>,
        partials: AsyncStream<String>.Continuation
    ) async throws -> String {
        guard let sourceFormat = makeSourceFormat() else { throw MacDictationTranscriber.TranscriberError.appleSpeechUnavailable }
        let transcriber = makeTranscriber(locale: locale)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: analyzerOptions)
        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try? await analyzer.setContext(context)
        }
        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: sourceFormat
        ) else {
            throw MacDictationTranscriber.TranscriberError.appleSpeechUnavailable
        }
        guard let converter = MacDictationStreamConverter(from: sourceFormat, to: targetFormat) else {
            throw MacDictationTranscriber.TranscriberError.failed("Apple Speech can't take this audio format")
        }

        let collector = Task<String, Error> {
            var finalized: [String] = []
            for try await result in transcriber.results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if result.isFinal {
                    if !text.isEmpty { finalized.append(text) }
                    partials.yield(finalized.joined(separator: " "))
                } else {
                    partials.yield((finalized + (text.isEmpty ? [] : [text])).joined(separator: " "))
                }
            }
            return finalized.joined(separator: " ")
        }

        let (analyzerInput, analyzerContinuation) = AsyncStream<AnalyzerInput>.makeStream()
        do {
            try await analyzer.start(inputSequence: analyzerInput)
            for await chunk in chunks {
                try Task.checkCancellation()
                if let buffer = converter.convert(chunk) {
                    analyzerContinuation.yield(AnalyzerInput(buffer: buffer))
                }
            }
            try Task.checkCancellation()
            analyzerContinuation.finish()
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            return try await collector.value
        } catch {
            analyzerContinuation.finish()
            await analyzer.cancelAndFinishNow()
            collector.cancel()
            throw error
        }
    }
}

/// Streaming format conversion for the Apple Speech feed (keeps resampler state across chunks).
private final class MacDictationStreamConverter {
    private let converter: AVAudioConverter?
    private let source: AVAudioFormat
    private let target: AVAudioFormat

    init?(from source: AVAudioFormat, to target: AVAudioFormat) {
        self.source = source
        self.target = target
        if source == target {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: source, to: target) else { return nil }
            self.converter = converter
        }
    }

    func convert(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = input.floatChannelData?[0] else { return nil }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        guard let converter else { return input }
        let ratio = target.sampleRate / max(1, source.sampleRate)
        let capacity = AVAudioFrameCount((Double(samples.count) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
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
        guard error == nil, status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

// MARK: - Complete dictation audio with independent HUD previews

/// The live session may skip quiet frames or fall behind. Only its HUD uses those results.
/// A separate, ordered worker decodes complete windows as they fill. At key-up we discard
/// pending previews and enqueue just the last incomplete window, including its overlap.
final class MacWholeUtteranceDictationSession: MacDictationRecognitionSession, Sendable {
    private struct State: Sendable {
        var windows: WhisperUtteranceDecoder.WindowBuffer
        var closed = false
        var cancelled = false
        var ended = false
    }

    let partials: AsyncStream<String>?
    private let partialsContinuation: AsyncStream<String>.Continuation
    private let preview: LiveTranscriptionFeeder
    private let jobs: AsyncStream<[Float]>.Continuation
    private let worker: Task<String, Error>
    private let engineID: String
    private let variant: String
    private let onEnd: @Sendable () -> Void
    private let state: OSAllocatedUnfairLock<State>
    private static let maxSamples = Int(MacDictationPreferences.maxUtteranceSeconds * 16_000)

    init(
        engineID: String,
        variant: String,
        configuration: WhisperUtteranceDecoder.Configuration,
        previewConfiguration: LiveTranscriptionSession.Configuration,
        previewDecode: @escaping LiveTranscriptionSession.Decoder,
        onEnd: @escaping @Sendable () -> Void,
        decode: @escaping WhisperUtteranceDecoder.WindowDecoder
    ) {
        self.engineID = engineID
        self.variant = variant
        self.onEnd = onEnd
        state = OSAllocatedUnfairLock(initialState: State(windows: .init(configuration: configuration)))

        let (partials, updates) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.partials = partials
        partialsContinuation = updates
        let committed = OSAllocatedUnfairLock(initialState: [String]())
        let live = LiveTranscriptionSession(configuration: previewConfiguration, decoder: previewDecode) { event in
            let parts = committed.withLock { segments in
                switch event {
                case .partial(let text, _):
                    return text.isEmpty ? segments : segments + [text]
                case .final(let text, _, _, _):
                    if !text.isEmpty { segments.append(text) }
                    return segments
                }
            }
            if !parts.isEmpty { updates.yield(LiveTranscriptionSession.joinSegments(parts)) }
        }
        preview = LiveTranscriptionFeeder(priority: .userInitiated, onError: .stop) { samples, emitPartial in
            try await live.append(samples: samples, emitPartial: emitPartial)
        }

        let (stream, jobs) = AsyncStream<[Float]>.makeStream()
        self.jobs = jobs
        worker = Task.detached(priority: .userInitiated) {
            var chunks = [String]()
            for await window in stream {
                try Task.checkCancellation()
                let text = try await WhisperUtteranceDecoder.decode(
                    samples: window, configuration: configuration, decode: decode
                )
                if !text.isEmpty { chunks.append(text) }
            }
            try Task.checkCancellation()
            return WhisperUtteranceDecoder.stitchOverlappingChunks(chunks, maxOverlapWords: configuration.maxOverlapWords)
        }
    }

    deinit { cancel() }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        state.withLock { state in
            guard !state.closed else { return }
            let remaining = Self.maxSamples - state.windows.totalSamples
            guard remaining > 0 else { return }
            for window in state.windows.append(samples.prefix(remaining)) {
                jobs.yield(window)
            }
            preview.push(samples)
        }
    }

    func finish() async throws -> MacDictationTranscription {
        let start = ContinuousClock.now
        let count = try state.withLock { state in
            if state.cancelled { throw CancellationError() }
            guard !state.closed else {
                throw MacDictationTranscriber.TranscriberError.failed("Dictation already finished")
            }
            state.closed = true
            preview.cancel()
            partialsContinuation.finish()
            if let tail = state.windows.takeTail() { jobs.yield(tail) }
            jobs.finish()
            return state.windows.totalSamples
        }
        defer { endHoldOnce() }
        let text = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            self.cancel()
        }
        try Task.checkCancellation()
        if state.withLock({ $0.cancelled }) { throw CancellationError() }
        return MacDictationTranscription(
            rawText: text,
            engineID: engineID,
            model: variant,
            audioDurationMs: Int((Double(count) / 16.0).rounded()),
            finishMs: MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
        )
    }

    func cancel() {
        state.withLock { state in
            state.cancelled = true
            state.closed = true
        }
        preview.cancel()
        partialsContinuation.finish()
        worker.cancel()
        jobs.finish()
        endHoldOnce()
    }

    private func endHoldOnce() {
        let first = state.withLock { state -> Bool in
            defer { state.ended = true }
            return !state.ended
        }
        if first { onEnd() }
    }
}
#endif
