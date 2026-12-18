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
    /// When `true` (opt-in Whisper Mode), bypasses `-44.4 dBFS` (`LiveTranscriptionSession`) and
    /// `-52 dBFS` (`DictationPhraseSegmenter`) energy gates and decodes the whole utterance on release.
    var whisperMode: Bool = false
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

/// One dictation's recognition, fed while the user speaks. Parakeet decodes phrase by phrase in
/// the background (cut at pauses) and decodes only the open tail on `finish()`; Apple Speech
/// streams buffers into `SpeechAnalyzer` as they arrive. Both publish `partials`.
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
            // remove it between phrase decodes (no new hold while a removal is fenced).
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
                // first phrase decode waits for it.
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
            if context.whisperMode {
                let whisperConfig = WhisperUtteranceDecoder.Configuration(
                    maxWindowSamples: 15 * CohereLoopGuard.sampleRate,
                    overlapSamples: 2 * CohereLoopGuard.sampleRate,
                    minimumClipSamples: ParakeetModelStore.dictationMinimumSamples
                )
                return MacWholeUtteranceDictationSession(
                    engineID: ParakeetModelCatalog.engineID,
                    variant: variant,
                    configuration: whisperConfig,
                    onEnd: { ledger.release(variant) },
                    decode: parakeetDecode
                )
            }
            return MacParakeetDictationSession(variant: variant, onEnd: { ledger.release(variant) }, decode: parakeetDecode)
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
            if context.whisperMode {
                return MacWholeUtteranceDictationSession(
                    engineID: CohereModelCatalog.engineID,
                    variant: variant,
                    configuration: .cohere,
                    onEnd: { ledger.release(variant) }
                ) { samples in
                    do {
                        return try await gate.run {
                            let out = try await store.transcribeDictationWindow(
                                samples: samples,
                                locale: locale,
                                variant: variant,
                                includeTiming: false
                            )
                            return out.text
                        }
                    } catch {
                        throw Self.mapError(error)
                    }
                }
            }
            let liveConfig = activeEngine.cohereLiveDictationConfiguration ?? .cohereNanoDictation
            return MacLiveCohereDictationSession(
                variant: variant,
                configuration: liveConfig,
                onEnd: { ledger.release(variant) }
            ) { samples, includeTiming in
                do {
                    return try await gate.run {
                        let out = try await store.transcribeDictationWindow(
                            samples: samples,
                            locale: locale,
                            variant: variant,
                            includeTiming: includeTiming
                        )
                        return LiveTranscriptionDecodeResult(text: out.text, words: out.words)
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
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
        defer {
            if waiters.isEmpty {
                busy = false
            } else {
                waiters.removeFirst().resume()
            }
        }
        try Task.checkCancellation()
        return try await operation()
    }

    /// Runs `operation` only if the gate is currently idle (used for coalesced GPU clock wakes
    /// so they never queue ahead of or behind active decodes).
    func tryRunIfIdle(_ operation: @Sendable () async -> Void) async {
        guard !busy else { return }
        busy = true
        defer {
            if waiters.isEmpty {
                busy = false
            } else {
                waiters.removeFirst().resume()
            }
        }
        await operation()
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

// MARK: - Parakeet phrase decoding

/// Parakeet session with phrase decoding. FluidAudio pads every clip to its 15 s window (one
/// encoder pass is a fixed floor) and splits longer clips into several windows, so decoding the
/// whole utterance on release would cost more the longer the user spoke. Instead the utterance is
/// cut into phrases at pauses while the user speaks, each closed phrase is decoded in the
/// background, and `finish()` decodes only the open tail: release-time work is at most one
/// window regardless of length.
final class MacParakeetDictationSession: MacDictationRecognitionSession, @unchecked Sendable {
    typealias Decode = @Sendable ([Float]) async throws -> String

    /// Bench/diagnostics numbers for one session (no text).
    struct Stats: Sendable, Equatable {
        /// Phrases closed while speaking (decoded in the background).
        var closedPhrases = 0
        /// Background phrase decode times.
        var phraseDecodeMs: [Int] = []
        /// The open tail decoded in `finish()` (nil when it had no speech).
        var tailDecodeMs: Int?
        var tailSamples = 0
        /// Time `finish()` spent waiting for background phrases before its own tail decode.
        var backlogWaitMs = 0
    }

    private struct Job: Sendable {
        var samples: [Float]
        var isTail: Bool
    }

    private struct State {
        var segmenter = DictationPhraseSegmenter()
        var closed = false
    }

    /// Shared with the worker task (which must not retain the session).
    private final class Shared: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(uncheckedState: (cancelled: false, ended: false, stats: Stats(), finishStarted: ContinuousClock.Instant?.none))
        private let onEnd: (@Sendable () -> Void)?
        init(onEnd: (@Sendable () -> Void)?) { self.onEnd = onEnd }
        var isCancelled: Bool { lock.withLockUnchecked { $0.cancelled } }
        func cancel() { lock.withLockUnchecked { $0.cancelled = true } }
        var stats: Stats { lock.withLockUnchecked { $0.stats } }
        func update(_ body: (inout Stats) -> Void) { lock.withLockUnchecked { body(&$0.stats) } }
        func markFinishStarted() { lock.withLockUnchecked { $0.finishStarted = .now } }
        var finishStarted: ContinuousClock.Instant? { lock.withLockUnchecked { $0.finishStarted } }
        /// Ends the session's model hold (once).
        func end() {
            let first = lock.withLockUnchecked { state -> Bool in
                defer { state.ended = true }
                return !state.ended
            }
            if first { onEnd?() }
        }
    }

    private struct Outcome: Sendable {
        var texts: [String]
        var error: Error?
    }

    let partials: AsyncStream<String>?
    let engineID: String
    let variant: String
    private let partialsContinuation: AsyncStream<String>.Continuation
    private let jobs: AsyncStream<Job>.Continuation
    private let worker: Task<Outcome, Never>
    private let shared: Shared
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// `onEnd` runs once when the session ends: `finish()` returned (or threw), `cancel()` was
    /// called, or the session was dropped. The transcriber's model hold uses it.
    init(
        engineID: String = ParakeetModelCatalog.engineID,
        variant: String,
        onEnd: (@Sendable () -> Void)? = nil,
        decode: @escaping Decode
    ) {
        self.engineID = engineID
        self.variant = variant
        let (partials, partialsContinuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.partials = partials
        self.partialsContinuation = partialsContinuation
        let (jobStream, jobs) = AsyncStream<Job>.makeStream()
        self.jobs = jobs
        let shared = Shared(onEnd: onEnd)
        self.shared = shared
        worker = Task.detached(priority: .userInitiated) {
            var texts: [String] = []
            var failure: Error?
            for await job in jobStream {
                guard !shared.isCancelled, !Task.isCancelled, failure == nil else { continue }
                if job.isTail, let finishStarted = shared.finishStarted {
                    let waited = MacDictationTranscriber.milliseconds(ContinuousClock.now - finishStarted)
                    shared.update { $0.backlogWaitMs = waited }
                }
                let start = ContinuousClock.now
                do {
                    let text = try await decode(job.samples)
                    let elapsed = MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
                    shared.update { stats in
                        if job.isTail {
                            stats.tailDecodeMs = elapsed
                        } else {
                            stats.phraseDecodeMs.append(elapsed)
                        }
                    }
                    if !text.isEmpty { texts.append(text) }
                    if !job.isTail, !shared.isCancelled {
                        partialsContinuation.yield(texts.joined(separator: " "))
                    }
                } catch {
                    failure = error
                }
            }
            return Outcome(texts: texts, error: failure)
        }
    }

    deinit {
        // Dropped without finish/cancel: nothing will read its text.
        shared.cancel()
        worker.cancel()
        jobs.finish()
        partialsContinuation.finish()
        shared.end()
    }

    var stats: Stats { shared.stats }

    /// Audio thread: buffers the chunk and queues any phrase that just closed. Never blocks on decoding.
    func append(_ samples: [Float]) {
        state.withLockUnchecked { state in
            guard !state.closed else { return }
            for phrase in state.segmenter.append(samples) {
                shared.update { $0.closedPhrases += 1 }
                jobs.yield(Job(samples: phrase, isTail: false))
            }
        }
    }

    func finish() async throws -> MacDictationTranscription {
        let start = ContinuousClock.now
        shared.markFinishStarted()
        let (tail, totalSamples, wasClosed) = state.withLockUnchecked { state -> ([Float]?, Int, Bool) in
            guard !state.closed else { return (nil, state.segmenter.totalSamples, true) }
            state.closed = true
            return (state.segmenter.closeTail(), state.segmenter.totalSamples, false)
        }
        guard !wasClosed else {
            throw shared.isCancelled ? CancellationError() : MacDictationTranscriber.TranscriberError.failed("Dictation already finished")
        }
        if let tail {
            shared.update { $0.tailSamples = tail.count }
            jobs.yield(Job(samples: tail, isTail: true))
        }
        jobs.finish()
        let outcome = await worker.value
        // Every decode of this session is over: release the model hold.
        shared.end()
        partialsContinuation.finish()
        if tail == nil {
            shared.update { $0.backlogWaitMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - start) }
        }
        if shared.isCancelled { throw CancellationError() }
        if let error = outcome.error { throw error }
        let text = outcome.texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return MacDictationTranscription(
            rawText: text,
            engineID: engineID,
            model: variant,
            audioDurationMs: Int((Double(totalSamples) / 16.0).rounded()),
            finishMs: MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
        )
    }

    /// Queued phrases never decode (the worker is cancelled, and a decode waiting for the shared
    /// decoder re-checks after acquiring it). The model hold ends now: an in-flight decode is
    /// still covered by the store's own in-flight count, and a cancelled decode never loads.
    func cancel() {
        shared.cancel()
        worker.cancel()
        state.withLockUnchecked { $0.closed = true }
        jobs.finish()
        partialsContinuation.finish()
        shared.end()
    }
}

/// Splits one dictation (16 kHz mono) into phrases while it is spoken.
///
/// - A phrase closes at a pause once it holds ≥ 1 s: ≥ 360 ms below the speech threshold, or
///   ≥ 200 ms once the phrase is past 6 s. The cut falls in the middle of the pause, so both sides
///   keep some quiet around their words.
/// - A phrase that reaches 12 s without such a pause is cut at the quietest 100 ms of its last
///   2 s, so no phrase (and no tail) needs more than one 15 s window.
/// - Quiet before the first speech is trimmed to 300 ms; a tail with no speech is skipped.
struct DictationPhraseSegmenter: Sendable {
    struct Configuration: Sendable {
        var minimumPhraseSamples = 16_000
        var pauseSamples = 5_760
        var longPhraseSamples = 96_000
        var longPhrasePauseSamples = 3_200
        var forceCutSamples = 192_000
        var forceSearchSamples = 32_000
        var leadingQuietSamples = 4_800
        var trailingQuietSamples = 4_800
        /// Silence appended after an open tail so the decoder sees its last word end.
        var tailPaddingSamples = 3_200
        var minimumClipSamples = ParakeetModelStore.dictationMinimumSamples
    }

    private static let frame = MacDictationSpeechDetector.frameSamples

    let configuration: Configuration
    private var samples: [Float] = []
    private var segmentStart = 0
    private var analyzedSamples = 0
    private var frameDB: [Float] = []
    private var detector = MacDictationSpeechDetector()
    private var openHasSpeech = false
    private var quietRunFrames = 0

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        samples.reserveCapacity(16_000 * 30)
        frameDB.reserveCapacity(1_500)
    }

    var totalSamples: Int { samples.count }

    /// Appends a chunk and returns the phrases that closed (each ready to decode).
    mutating func append(_ chunk: [Float]) -> [[Float]] {
        samples.append(contentsOf: chunk)
        var closed: [[Float]] = []
        let frame = Self.frame
        while analyzedSamples + frame <= samples.count {
            let start = analyzedSamples
            let db = samples.withUnsafeBufferPointer {
                MacDictationSpeechDetector.decibels(of: UnsafeBufferPointer(rebasing: $0[start..<(start + frame)]))
            }
            let isSpeech = detector.isSpeech(dB: db)
            frameDB.append(db)
            analyzedSamples += frame
            if isSpeech {
                openHasSpeech = true
                quietRunFrames = 0
            } else {
                quietRunFrames += 1
            }
            if let phrase = cutIfReady() {
                closed.append(phrase)
            }
        }
        return closed
    }

    /// The open tail to decode on release (padded), or nil when it holds no speech.
    mutating func closeTail() -> [Float]? {
        var hasSpeech = openHasSpeech
        if !hasSpeech, samples.count > analyzedSamples {
            let start = analyzedSamples
            let db = samples.withUnsafeBufferPointer {
                MacDictationSpeechDetector.decibels(of: UnsafeBufferPointer(rebasing: $0[start...]))
            }
            hasSpeech = db > detector.thresholdDB
        }
        guard hasSpeech, samples.count > segmentStart else { return nil }
        var end = samples.count
        let trailingQuiet = quietRunFrames * Self.frame
        if trailingQuiet > configuration.trailingQuietSamples {
            end = max(segmentStart, analyzedSamples - trailingQuiet + configuration.trailingQuietSamples)
        }
        var tail = Array(samples[segmentStart..<end])
        tail.append(contentsOf: repeatElement(0, count: configuration.tailPaddingSamples))
        return padded(tail)
    }

    private mutating func cutIfReady() -> [Float]? {
        let config = configuration
        let openLength = analyzedSamples - segmentStart
        guard openHasSpeech else {
            // Only quiet so far: keep just enough lead-in for a soft first syllable.
            if openLength > config.leadingQuietSamples + Self.frame {
                segmentStart = analyzedSamples - config.leadingQuietSamples
            }
            return nil
        }
        let quietSamples = quietRunFrames * Self.frame
        let pauseNeeded = openLength >= config.longPhraseSamples ? config.longPhrasePauseSamples : config.pauseSamples
        if openLength >= config.minimumPhraseSamples, quietSamples >= pauseNeeded {
            let cut = analyzedSamples - (quietSamples / 2 / Self.frame) * Self.frame
            return close(at: cut, remainderHasSpeech: false)
        }
        if openLength >= config.forceCutSamples {
            return close(at: quietestCut(), remainderHasSpeech: true)
        }
        return nil
    }

    private mutating func close(at cut: Int, remainderHasSpeech: Bool) -> [Float] {
        let phrase = Array(samples[segmentStart..<cut])
        segmentStart = cut
        openHasSpeech = remainderHasSpeech
        return padded(phrase)
    }

    /// Middle of the quietest 100 ms in the open phrase's last 2 s (never inside its first second).
    private func quietestCut() -> Int {
        let frame = Self.frame
        let window = 5
        let lastFrame = analyzedSamples / frame
        let firstFrame = max(
            (segmentStart + configuration.minimumPhraseSamples) / frame,
            lastFrame - configuration.forceSearchSamples / frame
        )
        guard lastFrame - firstFrame >= window else { return analyzedSamples }
        var best = firstFrame
        var bestEnergy = Float.infinity
        for start in firstFrame...(lastFrame - window) {
            var sum: Float = 0
            for index in start..<(start + window) { sum += frameDB[index] }
            if sum < bestEnergy {
                bestEnergy = sum
                best = start
            }
        }
        return (best + window / 2) * frame
    }

    private func padded(_ clip: [Float]) -> [Float] {
        guard clip.count < configuration.minimumClipSamples + Self.frame else { return clip }
        return clip + [Float](repeating: 0, count: configuration.minimumClipSamples + Self.frame - clip.count)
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

// MARK: - Live Cohere 2.0 Nano dictation session (`LiveTranscriptionSession`, 15 s cap)

/// Live-streaming dictation session powered by `LiveTranscriptionSession(configuration: .cohereNano)`:
/// emits non-timestamped rolling partials every 0.3 s (inside Nano's fast 5 s / 15 s ANE shapes),
/// commits utterances at 1.0 s silence (retaining trailing silence) or at 15.0 s nonstop speech
/// using 2.0 s word-boundary holdback via `CohereTimingHeads`, and returns the stitched transcript
/// on `finish()`.
final class MacLiveCohereDictationSession: MacDictationRecognitionSession, @unchecked Sendable {
    typealias Decode = @Sendable (_ samples: [Float], _ includeTiming: Bool) async throws -> LiveTranscriptionDecodeResult

    private final class Shared: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(uncheckedState: (
            cancelled: false,
            closed: false,
            ended: false,
            committed: [String](),
            partial: ""
        ))
        private let onEnd: (@Sendable () -> Void)?
        init(onEnd: (@Sendable () -> Void)?) { self.onEnd = onEnd }

        var isCancelled: Bool { lock.withLockUnchecked { $0.cancelled } }
        var acceptsAudio: Bool { lock.withLockUnchecked { !$0.closed && !$0.cancelled } }

        func markClosed() -> Bool {
            lock.withLockUnchecked { state in
                let prev = state.closed
                state.closed = true
                return prev
            }
        }

        func cancel() {
            lock.withLockUnchecked { state in
                state.cancelled = true
                state.closed = true
            }
        }

        func applyEvent(_ event: LiveTranscriptionEvent) -> String? {
            lock.withLockUnchecked { state in
                guard !state.cancelled else { return nil }
                switch event {
                case .partial(let text, _):
                    state.partial = text
                case .final(let text, _, _, _):
                    if !text.isEmpty { state.committed.append(text) }
                    state.partial = ""
                }
                let parts = state.committed + (state.partial.isEmpty ? [] : [state.partial])
                return LiveTranscriptionSession.joinSegments(parts)
            }
        }

        func end() {
            let first = lock.withLockUnchecked { state -> Bool in
                defer { state.ended = true }
                return !state.ended
            }
            if first { onEnd?() }
        }
    }

    let partials: AsyncStream<String>?
    let variant: String
    private let partialsContinuation: AsyncStream<String>.Continuation
    /// Batches captured audio into the session: a slow model decodes everything captured meanwhile as
    /// one batch (one partial decode) instead of building a backlog of 0.1 s chunks, and the key-up
    /// batch skips the partial.
    private let feeder: LiveTranscriptionFeeder
    private let session: LiveTranscriptionSession
    private let shared: Shared
    private let decode: Decode
    /// The whole utterance, while it fits one model window (`wholeLimit` samples): at release it is
    /// decoded once and that text is used. The live segments are the preview. Their pause commits
    /// can cut a soft final sentence off, which then has too little loud speech to be decoded at all
    /// (CBT-87: "The text should appear where you click" lost on the MacBook Air at input volume 27).
    private let whole = OSAllocatedUnfairLock(uncheckedState: (samples: [Float](), overflowed: false))
    private let wholeLimit: Int

    init(
        variant: String,
        configuration: LiveTranscriptionSession.Configuration = .cohereNanoDictation,
        onEnd: (@Sendable () -> Void)? = nil,
        decode: @escaping Decode
    ) {
        self.variant = variant
        self.decode = decode
        self.wholeLimit = Int(configuration.maxSegmentSeconds * Double(configuration.sampleRate))
        let (partials, partialsContinuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.partials = partials
        self.partialsContinuation = partialsContinuation

        let shared = Shared(onEnd: onEnd)
        self.shared = shared

        let liveSession = LiveTranscriptionSession(configuration: configuration, decoder: decode) { event in
            if let preview = shared.applyEvent(event), !preview.isEmpty {
                partialsContinuation.yield(preview)
            }
        }
        self.session = liveSession

        self.feeder = LiveTranscriptionFeeder(priority: .userInitiated, onError: .stop) { samples, emitPartial in
            try await liveSession.append(samples: samples, emitPartial: emitPartial)
        }
    }

    deinit {
        shared.cancel()
        feeder.cancel()
        partialsContinuation.finish()
        shared.end()
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty, shared.acceptsAudio else { return }
        let limit = wholeLimit
        whole.withLockUnchecked { state in
            guard !state.overflowed else { return }
            if state.samples.count + samples.count > limit {
                state.overflowed = true
                state.samples = []
            } else {
                state.samples.append(contentsOf: samples)
            }
        }
        feeder.push(samples)
    }

    func finish() async throws -> MacDictationTranscription {
        let start = ContinuousClock.now
        guard !shared.markClosed() else {
            throw shared.isCancelled ? CancellationError() : MacDictationTranscriber.TranscriberError.failed("Dictation already finished")
        }
        let streamError = await feeder.close()
        let totalSamples = feeder.totalSamples
        if shared.isCancelled {
            partialsContinuation.finish()
            shared.end()
            throw CancellationError()
        }
        if let streamError {
            partialsContinuation.finish()
            shared.end()
            throw streamError
        }
        do {
            let summary = try await session.finish()
            var text = summary.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            // One window holds the whole utterance: decode it whole (CBT-87). Longer ones keep the
            // live segments, stitched as before.
            let utterance = whole.withLockUnchecked { state -> [Float]? in
                defer { state.samples = [] }
                return state.overflowed || state.samples.isEmpty ? nil : state.samples
            }
            if let utterance, !shared.isCancelled {
                let wholeText = try await decode(utterance, false).text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !wholeText.isEmpty { text = wholeText }
            }
            partialsContinuation.finish()
            shared.end()
            if shared.isCancelled { throw CancellationError() }
            return MacDictationTranscription(
                rawText: text,
                engineID: CohereModelCatalog.engineID,
                model: variant,
                audioDurationMs: Int((Double(totalSamples) / 16.0).rounded()),
                finishMs: MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
            )
        } catch {
            partialsContinuation.finish()
            shared.end()
            throw error
        }
    }

    func cancel() {
        shared.cancel()
        feeder.cancel()
        partialsContinuation.finish()
        shared.end()
    }
}

// MARK: - Whole-utterance Whisper Mode session (bypasses -44.4 dBFS / -52 dBFS energy VAD)

/// Used ONLY when `MacDictationPreferences.whisperMode` is on: buffers raw 16 kHz mono Float32 PCM
/// without gain normalization, `LocalVQE`, or mid-utterance energy gating, then decodes the full
/// utterance on release via `WhisperUtteranceDecoder` (preserving `CohereLoopGuard.isSilent` at
/// -60 dBFS as the digital-silence guard and fixed-overlap chunking only above the engine cap).
final class MacWholeUtteranceDictationSession: MacDictationRecognitionSession, @unchecked Sendable {
    typealias Decode = @Sendable ([Float]) async throws -> String

    private struct State {
        var samples: [Float] = []
        var closed = false
        var cancelled = false
        var ended = false
    }

    let partials: AsyncStream<String>? = nil
    let engineID: String
    let variant: String
    private let configuration: WhisperUtteranceDecoder.Configuration
    private let onEnd: (@Sendable () -> Void)?
    private let decode: Decode
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private static let maxSamples = Int(MacDictationPreferences.maxUtteranceSeconds * 16_000)

    init(
        engineID: String,
        variant: String,
        configuration: WhisperUtteranceDecoder.Configuration,
        onEnd: (@Sendable () -> Void)? = nil,
        decode: @escaping Decode
    ) {
        self.engineID = engineID
        self.variant = variant
        self.configuration = configuration
        self.onEnd = onEnd
        self.decode = decode
    }

    deinit {
        endHoldOnce()
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        state.withLockUnchecked { state in
            guard !state.closed, !state.cancelled else { return }
            let remaining = Self.maxSamples - state.samples.count
            guard remaining > 0 else { return }
            state.samples.append(contentsOf: samples.prefix(remaining))
        }
    }

    func finish() async throws -> MacDictationTranscription {
        let start = ContinuousClock.now
        let snapshot: (samples: [Float], wasClosed: Bool, wasCancelled: Bool) = state.withLockUnchecked { state in
            let out = (state.samples, state.closed, state.cancelled)
            state.closed = true
            state.samples.removeAll(keepingCapacity: false)
            return out
        }
        guard !snapshot.wasClosed else {
            endHoldOnce()
            throw snapshot.wasCancelled
                ? CancellationError()
                : MacDictationTranscriber.TranscriberError.failed("Dictation already finished")
        }
        defer { endHoldOnce() }
        if snapshot.wasCancelled || Task.isCancelled {
            throw CancellationError()
        }
        let text = try await WhisperUtteranceDecoder.decode(
            samples: snapshot.samples,
            configuration: configuration,
            decode: decode
        )
        let cancelled = state.withLockUnchecked { $0.cancelled }
        if cancelled || Task.isCancelled {
            throw CancellationError()
        }
        return MacDictationTranscription(
            rawText: text.trimmingCharacters(in: .whitespacesAndNewlines),
            engineID: engineID,
            model: variant,
            audioDurationMs: Int((Double(snapshot.samples.count) / 16.0).rounded()),
            finishMs: MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
        )
    }

    func cancel() {
        state.withLockUnchecked { state in
            state.cancelled = true
            state.closed = true
            state.samples.removeAll(keepingCapacity: false)
        }
        endHoldOnce()
    }

    private func endHoldOnce() {
        let first = state.withLockUnchecked { state -> Bool in
            defer { state.ended = true }
            return !state.ended
        }
        if first { onEnd?() }
    }
}
#endif
