#if os(macOS)
import AfterwordCore
import AVFoundation
import Foundation
import os
import Speech

/// The speech model a dictation runs on, once Automatic is settled.
enum MacDictationModel: Hashable, Sendable {
    /// Both with their variant.
    case cohere(String)
    case parakeet(String)
    case appleSpeech

    init(_ engine: MacDictationEngineChoice, parakeetVariant: String) {
        switch engine {
        case .cohere2B: self = .cohere(CohereModelCatalog.cohere2BID)
        case .cohereNano: self = .cohere(CohereModelCatalog.cohereNanoID)
        case .parakeet: self = .parakeet(parakeetVariant)
        case .appleSpeech, .automatic: self = .appleSpeech
        }
    }

    /// nil for a model push-to-talk doesn't run (Whisper).
    init?(_ ref: ASRModelRef) {
        switch (ref.engine, ref.variant) {
        case (CohereModelCatalog.engineID, let variant?): self = .cohere(variant)
        case (ParakeetModelCatalog.engineID, let variant?): self = .parakeet(variant)
        case (ASRModelRef.appleSpeechEngineID, _): self = .appleSpeech
        default: return nil
        }
    }

    var ref: ASRModelRef { ASRModelRef(engine: engineID, variant: variant) }

    /// The transcript engine ID.
    var engineID: String {
        switch self {
        case .cohere: CohereModelCatalog.engineID
        case .parakeet: ParakeetModelCatalog.engineID
        case .appleSpeech: AppleSpeechTranscriptionEngine.engineID
        }
    }

    /// nil for Apple Speech.
    var variant: String? {
        switch self {
        case .cohere(let variant), .parakeet(let variant): variant
        case .appleSpeech: nil
        }
    }

    /// "Cohere 2.0 (2B)", "Cohere 2.0 Nano", "Fluid Speech Pro", "Apple Speech".
    var name: String {
        switch self {
        case .cohere(CohereModelCatalog.cohere2BID): return "Cohere 2.0 (2B)"
        case .cohere: return "Cohere 2.0 Nano"
        case .parakeet(let variant):
            // "Fluid Speech Pro (Multilingual)" → "Fluid Speech Pro"
            return ParakeetModelCatalog.displayName(for: variant).prefix { $0 != "(" }.trimmingCharacters(in: .whitespaces)
        case .appleSpeech: return "Apple Speech"
        }
    }

    func supports(_ locale: Locale?) -> Bool {
        switch self {
        case .cohere: CohereModelCatalog.supportsLocale(locale)
        case .parakeet(let variant): ParakeetModelCatalog.supportsLocale(locale, for: variant)
        case .appleSpeech: true
        }
    }
}

/// What one recognition session is primed with. `contextualStrings` are the personal dictionary's
/// terms (Apple Speech contextual strings); `boostingTerms` includes pinned project symbols
/// under their own separate budget for FluidAudio CTC `VocabularyBoostingSession`.
struct MacDictationRecognitionContext: Sendable {
    var locale: Locale?
    var contextualStrings: [String]
    var boostingTerms: [String] = []
    var vocabularyBoostingEnabled: Bool = false
    /// The Verbatim style: Cohere keeps fillers its clean mode leaves out.
    var verbatim: Bool = false
    #if AFTERWORD_OWNER_BUILD
    /// What the hub has learned, for Cohere 2B's final text.
    var learnedTerms: MacLearnedTerms?
    #endif

    /// What Cohere 2B leans towards, asked for as each window is decoded.
    var biasTerms: [String] {
        #if AFTERWORD_OWNER_BUILD
        contextualStrings + (learnedTerms?.current ?? [])
        #else
        contextualStrings
        #endif
    }
}

#if AFTERWORD_OWNER_BUILD
/// The hub's learned terms for one dictation, which may turn out to be private after it has begun.
final class MacLearnedTerms: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (isWithheld: false, version: 0))

    /// Monotonic version that bumps when `withhold()` runs so earlier windows decoded with hub terms are re-decoded.
    var version: Int { state.withLock(\.version) }

    /// What the hub last said, without the terms the owner ignores. From memory, never the network.
    var current: [String] {
        guard !state.withLock(\.isWithheld) else { return [] }
        return HubContextClient.shared.snapshot()?.ignoring(AutoDomainTermBlocklist.shared.terms).autoDomainTerms ?? []
    }

    /// The Private section hears nothing of the hub's from here on.
    func withhold() {
        state.withLock { state in
            guard !state.isWithheld else { return }
            state.isWithheld = true
            state.version += 1
        }
    }
}
#endif

struct MacDictationTranscription: Sendable, Equatable {
    var rawText: String
    var engineID: String
    /// The Cohere or Parakeet variant, or nil for Apple Speech.
    var model: String?
    /// Audio the engine received (excludes muted time).
    var audioDurationMs: Int
    /// `finish()` → text, in ms (the ASR share of release-to-insert).
    var finishMs: Int
}

/// One dictation's recognition, fed while the user speaks.
protocol MacDictationRecognitionSession: MacDictationSampleSink {
    /// Live partial text, if the engine produces it.
    var partials: AsyncStream<String>? { get }
    func finish() async throws -> MacDictationTranscription
    func cancel()
}

/// Mac dictation's dedicated, permanently warm speech engine. It has its own model stores, so
/// dictation never waits behind the library's transcription queue. It never downloads models
/// (Settings → Transcription does); a missing model is an error, never a silent switch to
/// another engine.
actor MacDictationTranscriber {
    enum TranscriberError: LocalizedError, Equatable {
        case modelNotInstalled(MacDictationModel)
        case appleSpeechUnavailable
        case appleSpeechModelInstalling(String)
        case unsupportedLocale(String)
        /// Settings is removing this model's files.
        case modelBeingRemoved(MacDictationModel)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .modelNotInstalled(let model):
                let variant = model.variant ?? ""
                let name = ParakeetModelCatalog.preset(for: variant)?.displayName
                    ?? CohereModelCatalog.preset(for: variant)?.displayName ?? model.name
                return "Download the \(name) model in Settings → Transcription"
            case .modelBeingRemoved(let model): return "\(model.name) is being removed in Settings → Transcription"
            case .appleSpeechUnavailable: return "Apple Speech isn't available on this Mac"
            case .appleSpeechModelInstalling(let locale): return "Apple Speech is still installing \(locale)"
            case .unsupportedLocale(let locale): return "\(locale) isn't supported by this engine"
            case .failed(let reason): return reason
            }
        }
    }

    /// What one engine's store holds. Tracked here (not asked of the store) so `beginSession` never
    /// waits on a store that is busy loading a model.
    private struct Slot {
        var loaded: MacDictationModel?
        var loading: (model: MacDictationModel, task: Task<Void, Error>)?

        func holds(_ model: MacDictationModel) -> Bool { loaded == model || loading?.model == model }
    }

    private let log: AppLog
    private let parakeetStore: ParakeetModelStore
    private let cohereStore: CohereModelStore
    private let vocabularyBooster: MacVocabularyBooster?
    /// Where the dedicated Parakeet model runs (see `ParakeetDictationCompute`).
    private let compute: ParakeetDictationCompute
    private let decodeGate = MacDictationDecodeGate()
    /// Live sessions' holds on models, and models fenced off for removal.
    private let ledger = MacDictationModelLedger()
    /// "Fluid Speech Pro · ready", for Settings and the HUD.
    private var statusText = "Not loaded"
    /// Bumped by every warm-up/unload so a slow, superseded load can't overwrite newer state.
    private var stateGeneration = 0
    /// Apple Speech's resolved locale for the requested identifier ("" = system), once installed.
    private var appleSpeechReady: (requested: String, resolved: Locale)?
    /// By engine ID (Cohere, Parakeet). Dictation keeps one of them warm; the hub can load Cohere
    /// beside a Parakeet this Mac dictates with.
    private var slots: [String: Slot] = [:]
    private var lastGPUWakeAt: ContinuousClock.Instant?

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

    func installedParakeetVariants() -> Set<String> {
        parakeetStore.installedVariantsForDictation()
    }

    func installedCohereVariants() async -> Set<String> {
        await cohereStore.installedVariants()
    }

    /// Resolves `.automatic` to the best locally installed engine on this Mac; explicit choices stay strict.
    func resolveModel(_ engine: MacDictationEngineChoice, parakeetVariant: String) async -> MacDictationModel {
        guard engine == .automatic else { return MacDictationModel(engine, parakeetVariant: parakeetVariant) }
        let resolved = engine.resolved(
            installedCohereVariants: await cohereStore.installedVariants(),
            installedParakeetVariants: await parakeetStore.installedVariants(),
            preferredParakeetVariant: parakeetVariant,
            supportsAppleSpeech: SpeechTranscriber.isAvailable,
            chip: MacChipClass.current
        )
        return MacDictationModel(resolved.engine, parakeetVariant: resolved.parakeetVariant)
    }

    /// Whether `model` can dictate on this Mac now.
    func isReady(_ model: MacDictationModel) -> Bool {
        model == .appleSpeech ? SpeechTranscriber.isAvailable : isInstalled(model)
    }

    private func isInstalled(_ model: MacDictationModel) -> Bool {
        switch model {
        case .cohere(let variant): cohereStore.isInstalled(variant: variant)
        case .parakeet(let variant): parakeetStore.isInstalledForDictation(variant: variant)
        case .appleSpeech: true
        }
    }

    /// `model`'s name with what Cohere runs on: "Cohere 2.0 Nano (Metal 4 GPU)".
    private func label(_ model: MacDictationModel) -> String {
        guard case .cohere = model else { return model.name }
        return "\(model.name) (\(CohereModelCatalog.backendName))"
    }

    // MARK: - Warm-up

    /// Loads the engine now so the first dictation is fast (Parakeet / Cohere: dedicated
    /// model store; Apple Speech: checks the locale model and starts its install if missing).
    func warmUp(engine: MacDictationEngineChoice, parakeetVariant: String, locale: Locale?) async throws {
        stateGeneration += 1
        let generation = stateGeneration
        let model = await resolveModel(engine, parakeetVariant: parakeetVariant)
        for other in [CohereModelCatalog.engineID, ParakeetModelCatalog.engineID] where other != model.engineID {
            await unloadSlot(other)
        }
        guard model != .appleSpeech else { return try await warmUpAppleSpeech(locale: locale, generation: generation) }
        appleSpeechReady = nil
        let name = label(model)
        do {
            guard model.supports(locale) else { throw TranscriberError.unsupportedLocale(locale?.identifier ?? "unknown") }
            if slots[model.engineID]?.loaded != model {
                guard !isFenced(model) else { throw TranscriberError.modelBeingRemoved(model) }
                guard isInstalled(model) else { throw TranscriberError.modelNotInstalled(model) }
                setStatus("\(name) · loading…", generation)
                try await load(model)
            }
            setStatus("\(name) · ready", generation)
        } catch {
            let problem = switch error as? TranscriberError {
            case .unsupportedLocale: "language not supported"
            case .modelBeingRemoved: "being removed"
            case .modelNotInstalled: "not downloaded"
            default: "couldn't load"
            }
            setStatus("\(name) · \(problem)", generation)
            throw error
        }
    }

    /// Display string for Settings/HUD, e.g. "Fluid Speech Pro · ready".
    func status() -> String { statusText }

    private func setStatus(_ text: String, _ generation: Int) {
        guard generation == stateGeneration else { return }
        statusText = text
    }

    /// One shared load per model (warm-up and a first press await the same one).
    private func loadTask(for model: MacDictationModel) -> Task<Void, Error> {
        if let loading = slots[model.engineID]?.loading, loading.model == model { return loading.task }
        let (cohereStore, parakeetStore, compute) = (cohereStore, parakeetStore, compute)
        let task = Task {
            switch model {
            case .cohere(let variant): _ = try await cohereStore.loadInstalledForDictation(variant: variant)
            case .parakeet(let variant): try await parakeetStore.loadInstalledForDictation(variant: variant, compute: compute)
            case .appleSpeech: break
            }
        }
        slots[model.engineID] = Slot(loading: (model, task))
        return task
    }

    private func load(_ model: MacDictationModel) async throws {
        let start = ContinuousClock.now
        let task = loadTask(for: model)
        // Superseded meanwhile (unloaded, another model): the slot is no longer this load's.
        func settle(_ slot: Slot?) -> Bool {
            guard slots[model.engineID]?.loading?.task == task else { return false }
            slots[model.engineID] = slot
            return true
        }
        do {
            try await task.value
            if settle(Slot(loaded: model)) {
                log.info("Dictation loaded \(label(model)) in \(Self.milliseconds(ContinuousClock.now - start)) ms")
            }
        } catch {
            _ = settle(nil)
            let mapped = Self.mapError(error, model: model)
            log.error("Dictation could not load \(label(model)): \(mapped.localizedDescription)")
            throw mapped
        }
    }

    /// Frees the model (dictation turned off, or the engine is reloading).
    func unload() async {
        stateGeneration += 1
        appleSpeechReady = nil
        statusText = "Not loaded"
        await unloadSlot(ParakeetModelCatalog.engineID)
        await unloadSlot(CohereModelCatalog.engineID)
        await vocabularyBooster?.unload()
    }

    private func unloadSlot(_ engineID: String) async {
        slots.removeValue(forKey: engineID)?.loading?.task.cancel()
        if engineID == CohereModelCatalog.engineID {
            lastGPUWakeAt = nil
            await cohereStore.unloadDictationModel()
        } else if !(await parakeetStore.unloadDictationModel()) {
            log.warning("Dictation could not free its Parakeet model yet (in-flight work outlasted the timeout)")
        }
    }

    private func warmUpAppleSpeech(locale: Locale?, generation: Int) async throws {
        let name = MacDictationModel.appleSpeech.name
        let resolved: Locale
        do {
            resolved = try await resolveAppleSpeechLocale(locale)
        } catch let error as TranscriberError {
            let problem = switch error {
            case .appleSpeechModelInstalling(let id): "installing \(id)"
            case .unsupportedLocale: "language not supported"
            default: "unavailable"
            }
            setStatus("\(name) · \(problem)", generation)
            throw error
        }
        setStatus("\(name) · loading…", generation)
        let start = ContinuousClock.now
        await MacAppleSpeechDictationSession.prewarm(locale: resolved)
        log.info("Dictation prepared Apple Speech (\(resolved.identifier)) in \(Self.milliseconds(ContinuousClock.now - start)) ms")
        setStatus("\(name) · ready", generation)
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
        appleSpeechReady = (locale?.identifier ?? "", resolved)
        return resolved
    }

    // MARK: - Sessions

    /// Starts a session for one dictation. Must return quickly (the user is already speaking;
    /// audio that arrives before it returns is buffered by the controller's sink).
    func beginSession(
        engine: MacDictationEngineChoice,
        parakeetVariant: String,
        context: MacDictationRecognitionContext
    ) async throws -> any MacDictationRecognitionSession {
        let model = await resolveModel(engine, parakeetVariant: parakeetVariant)
        let locale = context.locale
        if model == .appleSpeech {
            let resolved = if let ready = appleSpeechReady, ready.requested == locale?.identifier ?? "" {
                ready.resolved
            } else {
                try await resolveAppleSpeechLocale(locale)
            }
            return MacAppleSpeechDictationSession(locale: resolved, contextualStrings: context.contextualStrings)
        }
        guard model.supports(locale) else { throw TranscriberError.unsupportedLocale(locale?.identifier ?? "unknown") }
        // The session holds the model until it finishes or is cancelled, so Settings can't remove it
        // between windows (no new hold while a removal is fenced).
        liftFenceIfSettled(model)
        guard ledger.hold(model) else { throw TranscriberError.modelBeingRemoved(model) }
        if slots[model.engineID]?.holds(model) != true {
            guard isInstalled(model) else {
                ledger.release(model)
                statusText = "\(model.name) · not downloaded"
                throw TranscriberError.modelNotInstalled(model)
            }
            // Not loaded yet (first press, or after a switch): load in the background; the first
            // window decode waits for it.
            _ = loadTask(for: model)
            Task { try? await self.warmUp(engine: engine, parakeetVariant: parakeetVariant, locale: locale) }
        }
        if claimGPUWake(model) {
            // Skipped when the decode gate is busy: the GPU is awake then.
            let (gate, store, variant) = (decodeGate, cohereStore, model.variant ?? "")
            Task.detached(priority: .userInitiated) {
                await gate.tryRunIfIdle { await store.wakeDictationGPU(variant: variant) }
            }
        }
        let (ledger, gate) = (ledger, decodeGate)
        let (preview, decode) = (decoder(for: model, context: context), windowDecoder(for: model, context: context))
        var configuration = WhisperUtteranceDecoder.Configuration.cohere
        if case .parakeet = model {
            configuration = .parakeet
            configuration.minimumClipSamples = ParakeetModelStore.dictationMinimumSamples
        }
        let previewConfiguration: LiveTranscriptionSession.Configuration = switch model {
        case .cohere(CohereModelCatalog.cohereNanoID): .cohereNano
        case .parakeet: .parakeetDictation
        default: .general
        }
        #if AFTERWORD_OWNER_BUILD
        let learnedTerms = context.learnedTerms
        let biasVersion: @Sendable () -> Int = { learnedTerms?.version ?? 0 }
        #else
        let biasVersion: @Sendable () -> Int = { 0 }
        #endif
        return MacWindowDictationSession(model: model, windows: DictationWindowSession(
            configuration: configuration,
            preview: previewConfiguration,
            biasVersion: biasVersion,
            onEnd: { ledger.release(model) },
            previewDecode: { samples, includeTiming in
                try await gate.tryRunIfIdle { try await preview(samples, includeTiming) } ?? LiveTranscriptionDecodeResult(text: "")
            },
            decode: { samples in
                do {
                    return try await gate.run { try await decode(samples) }
                } catch {
                    throw Self.mapError(error, model: model)
                }
            }
        ))
    }

    /// Decodes one window as `model` hears it, with its words' times when asked. `leaning`: towards the context's terms,
    /// which only Cohere 2B was measured with.
    private func decoder(
        for model: MacDictationModel, context: MacDictationRecognitionContext, leaning: Bool = false
    ) -> LiveTranscriptionSession.Decoder {
        let locale = context.locale
        guard case .parakeet(let variant) = model else {
            let (store, variant, verbatim) = (cohereStore, model.variant ?? "", context.verbatim)
            let leans = leaning && variant == CohereModelCatalog.cohere2BID
            return { samples, includeTiming in
                let decoded = try await store.transcribeDictationWindow(
                    samples: samples, locale: locale, variant: variant, includeTiming: includeTiming, verbatim: verbatim,
                    biasTerms: leans ? context.biasTerms : []
                )
                return LiveTranscriptionDecodeResult(text: decoded.text, words: decoded.words)
            }
        }
        let (store, compute) = (parakeetStore, compute)
        return { samples, includeTiming in
            let decoded = try await store.transcribeDictationSamplesWithTimings(samples, locale: locale, variant: variant, compute: compute)
            return LiveTranscriptionDecodeResult(
                text: decoded.text, words: includeTiming ? ParakeetModelStore.words(from: decoded.tokenTimings) : []
            )
        }
    }

    /// Decodes one window for the text: like `decoder`, with Cohere 2B's leaning or Parakeet's vocabulary boosting. The
    /// HUD's preview has neither.
    private func windowDecoder(
        for model: MacDictationModel, context: MacDictationRecognitionContext
    ) -> WhisperUtteranceDecoder.WindowDecoder {
        guard case .parakeet(let variant) = model, context.vocabularyBoostingEnabled, !context.boostingTerms.isEmpty,
              let booster = vocabularyBooster, booster.isInstalled() else {
            let decode = decoder(for: model, context: context, leaning: true)
            return { try await decode($0, false).text }
        }
        let (store, compute) = (parakeetStore, compute)
        return { samples in
            let decoded = try await store.transcribeDictationSamplesWithTimings(
                samples, locale: context.locale, variant: variant, compute: compute
            )
            return await booster.rescoreIfApplicable(
                text: decoded.text, tokenTimings: decoded.tokenTimings, audioSamples: samples, terms: context.boostingTerms
            )
        }
    }

    /// Whether to wake the GPU's clocks now (a ~0.3 ms mel pass): Cohere is loaded, and nothing woke
    /// it in the last second.
    private func claimGPUWake(_ model: MacDictationModel) -> Bool {
        let now = ContinuousClock.now
        guard case .cohere = model, slots[model.engineID]?.loaded == model,
              lastGPUWakeAt.map({ now - $0 >= .seconds(1) }) ?? true else { return false }
        lastGPUWakeAt = now
        return true
    }

    // MARK: - Removal

    /// Settings wants to delete `model`'s files. Returns false (refuse; nothing unloaded) while a
    /// live dictation session holds the model (from `beginSession` until its `finish` returns or
    /// `cancel` is called); otherwise fences the model (no new session, warm-up, or load can
    /// claim it until its files are gone, or for `MacDictationModelLedger.fenceLifetime` if the
    /// removal never happens), unloads it, and returns true only once it is really released. An
    /// unload that can't finish (an in-flight decode or load outlasting the timeout) returns false
    /// and lifts the fence.
    func releaseForRemoval(_ model: MacDictationModel) async -> Bool {
        guard ledger.fence(model) else {
            log.info("Dictation holds \(model.name) in a live session; not releasing it")
            return false
        }
        let wasCurrent = slots[model.engineID]?.holds(model) == true
        if wasCurrent {
            // A cancelled load never installs its model (the store checks after loading).
            slots.removeValue(forKey: model.engineID)?.loading?.task.cancel()
        }
        let released = switch model {
        case .cohere(let variant): await cohereStore.releaseDictationModel(variant: variant)
        case .parakeet(let variant): await parakeetStore.releaseDictationModel(variant: variant)
        case .appleSpeech: true
        }
        guard released else {
            ledger.unfence(model)
            log.warning("Dictation could not release \(model.name) for removal")
            return false
        }
        if wasCurrent {
            stateGeneration += 1
            statusText = "Not loaded"
        }
        return true
    }

    private func isFenced(_ model: MacDictationModel) -> Bool {
        liftFenceIfSettled(model)
        return ledger.isFenced(model)
    }

    private func liftFenceIfSettled(_ model: MacDictationModel) {
        ledger.liftFenceIfSettled(model) { isInstalled(model) }
    }

    // MARK: - Hub (a paired iPhone's or Mac's dictations, decoded here)

    #if AFTERWORD_OWNER_BUILD
    private static let hubModel = MacDictationModel.cohere(CohereModelCatalog.cohere2BID)

    /// Best-effort warm of Cohere 2.0 (2B) + Metal 4 GPU clocks when a remote phone/Air starts
    /// dictating (`GET /v1/ping` → `hub-transcribe.sock`). Never evicts another warm variant and
    /// skips immediately if `decodeGate` is busy.
    func warmCohere2BForHub() async {
        let model = Self.hubModel
        guard !isFenced(model), slots[model.engineID]?.loaded ?? model == model else { return }
        let store = cohereStore
        await decodeGate.tryRunIfIdle(asWarm: true) { [weak self] in
            guard let self, await self.loadHubModel() == nil, await self.claimGPUWake(model) else { return }
            await store.wakeDictationGPU(variant: model.variant ?? "")
        }
    }

    /// Ensures Cohere 2.0 (2B) is loaded without replacing a different warm model (e.g. Nano on Air).
    /// Returns an error message on failure, or nil when 2B is ready.
    private func loadHubModel() async -> String? {
        let model = Self.hubModel
        if let slot = slots[model.engineID] {
            if slot.loaded == model { return nil }
            guard slot.holds(model) else { return "another dictation model is \(slot.loaded == nil ? "loading" : "active")" }
        }
        guard isInstalled(model) else { return "Cohere 2.0 (2B) not installed" }
        do {
            try await load(model)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Stateless Cohere 2.0 (2B) decode for a paired iPhone or Mac over Tailscale (`POST /v1/transcribe`).
    /// Acquires `decodeGate` non-blockingly BEFORE loading so a busy decode returns `busy` immediately
    /// without stalling or replacing another warm model.
    func transcribeForHub(
        samples: [Float], locale: Locale?, biasTerms: [String] = []
    ) async -> HubTranscribeSocketServer.Response {
        let model = Self.hubModel
        guard model.supports(locale) else { return .error(code: "invalid", message: "locale not supported") }
        liftFenceIfSettled(model)
        guard ledger.hold(model) else {
            return .error(code: "unavailable", message: "Cohere 2.0 (2B) is being removed")
        }
        defer { ledger.release(model) }
        let decode = windowDecoder(for: model, context: MacDictationRecognitionContext(locale: locale, contextualStrings: biasTerms))
        let response = await decodeGate.tryRunDecodeWaitingOnlyOnWarm { [weak self] () async -> HubTranscribeSocketServer.Response in
            guard let self else { return .error(code: "unavailable", message: "transcriber unavailable") }
            if let problem = await self.loadHubModel() { return .error(code: "unavailable", message: problem) }
            let started = ContinuousClock.now
            do {
                let text = try await WhisperUtteranceDecoder.decode(samples: samples, configuration: .cohere, decode: decode)
                return .ok(
                    text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                    engine: model.variant ?? "",
                    asrMs: Self.milliseconds(ContinuousClock.now - started),
                    audioMs: samples.count / 16
                )
            } catch {
                return .error(code: "failed", message: Self.mapError(error, model: model).localizedDescription)
            }
        }
        return response ?? .error(code: "busy", message: "hub engine busy")
    }
    #endif

    // MARK: - Helpers

    private static func mapError(_ error: Error, model: MacDictationModel) -> Error {
        switch error {
        case is CancellationError, is TranscriberError:
            return error
        case ParakeetDictationModelError.notInstalled:
            return TranscriberError.modelNotInstalled(model)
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

    static func milliseconds(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }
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

/// Which models live dictation sessions hold, and which Settings has fenced off for
/// removal. Synchronous (a lock, not an actor hop) so a session's hold ends the instant it
/// finishes or is cancelled, and holding and fencing exclude each other atomically.
final class MacDictationModelLedger: Sendable {
    /// A fence outlives a removal that never happened (Settings failed to delete) by this much.
    static let fenceLifetime: Duration = .seconds(30)

    private struct State {
        var holds: [MacDictationModel: Int] = [:]
        var fences: [MacDictationModel: ContinuousClock.Instant] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    /// Holds `model` for one session; false while it is fenced for removal.
    func hold(_ model: MacDictationModel) -> Bool {
        lock.withLock { state in
            guard state.fences[model] == nil else { return false }
            state.holds[model, default: 0] += 1
            return true
        }
    }

    func release(_ model: MacDictationModel) {
        lock.withLock { state in
            let remaining = (state.holds[model] ?? 0) - 1
            state.holds[model] = remaining > 0 ? remaining : nil
        }
    }

    /// Fences `model` for removal; false (nothing fenced) while a session holds it.
    func fence(_ model: MacDictationModel) -> Bool {
        lock.withLock { state in
            guard (state.holds[model] ?? 0) == 0 else { return false }
            state.fences[model] = .now
            return true
        }
    }

    func unfence(_ model: MacDictationModel) {
        lock.withLock { _ = $0.fences.removeValue(forKey: model) }
    }

    func isFenced(_ model: MacDictationModel) -> Bool {
        lock.withLock { $0.fences[model] != nil }
    }

    /// Lifts `model`'s fence once its files are gone (a later download is then usable) or the
    /// fence has outlived `fenceLifetime` (the removal failed or never ran).
    func liftFenceIfSettled(_ model: MacDictationModel, isInstalled: () -> Bool) {
        guard let fencedAt = lock.withLock({ $0.fences[model] }) else { return }
        let expired = ContinuousClock.now - fencedAt >= Self.fenceLifetime
        guard expired || !isInstalled() else { return }
        lock.withLock { state in
            if state.fences[model] == fencedAt { state.fences[model] = nil }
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
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber], considering: MacDictationAudioFile.format)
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
            throw error
        }
        partialsContinuation.finish()
        return MacDictationTranscription(
            rawText: text.trimmingCharacters(in: .whitespacesAndNewlines),
            engineID: AppleSpeechTranscriptionEngine.engineID,
            model: nil,
            audioDurationMs: samples / 16,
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
        let transcriber = makeTranscriber(locale: locale)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: analyzerOptions)
        if !contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = contextualStrings
            try? await analyzer.setContext(context)
        }
        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: MacDictationAudioFile.format
        ) else {
            throw MacDictationTranscriber.TranscriberError.appleSpeechUnavailable
        }
        guard let converter = MacDictationStreamConverter(from: MacDictationAudioFile.format, to: targetFormat) else {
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
                if let captured = AVAudioPCMBuffer(chunk), let buffer = converter.convert(captured) {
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

private extension AVAudioPCMBuffer {
    /// 16 kHz mono samples as a buffer.
    convenience init?(_ samples: [Float]) {
        self.init(pcmFormat: MacDictationAudioFile.format, frameCapacity: AVAudioFrameCount(samples.count))
        guard let channel = floatChannelData?[0] else { return nil }
        channel.update(from: samples, count: samples.count)
        frameLength = AVAudioFrameCount(samples.count)
    }
}

// MARK: - Cohere and Parakeet

/// `DictationWindowSession` as a Mac dictation: names the model.
private final class MacWindowDictationSession: MacDictationRecognitionSession {
    private let model: MacDictationModel
    private let windows: DictationWindowSession

    init(model: MacDictationModel, windows: DictationWindowSession) {
        (self.model, self.windows) = (model, windows)
    }

    var partials: AsyncStream<String>? { windows.partials }

    func append(_ samples: [Float]) { windows.append(samples) }

    func finish() async throws -> MacDictationTranscription {
        let start = ContinuousClock.now
        let (text, samples) = try await windows.finish()
        return MacDictationTranscription(
            rawText: text,
            engineID: model.engineID,
            model: model.variant,
            audioDurationMs: samples / 16,
            finishMs: MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
        )
    }

    func cancel() { windows.cancel() }
}
#endif
