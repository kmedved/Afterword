import AfterwordCore
import AfterwordKeyboardKit
@preconcurrency import CoreML
import Foundation

/// Cohere Transcribe 2.0 Nano on the Neural Engine inside the keyboard's own process (adapted
/// from anomalyco/hex's `KeyboardCohereNano`, MIT), the way `KeyboardParakeet` runs Parakeet. It
/// loads only the compiled model Afterword put in the App Group (`CohereNanoModelStore`, marked
/// complete), never downloading or compiling anything, and only on iPhones with 8 GB or more
/// (`CohereNanoKeyboardPolicy`). Loading it unloads Parakeet first: the keyboard never holds both.
///
/// It loads after the keyboard's first frame (`warmUp`) and stays while the keyboard's process
/// lives, until a memory warning. A load that doesn't land on the Neural Engine is set aside for
/// the process, and two loads in a row that ended the process set it aside for a day
/// (`KeyboardModelLoadGuard`). Dictation never waits for a load: until the model is ready, or for
/// a recording longer than one 35 s window or without the room it needs (`KeyboardParakeetBudget`),
/// `transcribe` says why and the dictation goes to Apple Speech, which the diagnostics log shows.
@MainActor
final class KeyboardCohereNano {
    static let shared = KeyboardCohereNano()

    /// The engine's name in the diagnostics log and the bench.
    static let engineID = "cohere-nano"

    enum State: Equatable {
        case idle
        case loading
        case ready
        case unavailable(reason: String)
    }

    struct Transcript {
        let text: String
        let engine: String
    }

    struct Unavailable: Error {
        let reason: String

        /// The model is loading, or queued to (`KeyboardLocalDictation.recognize` may wait for it).
        static let stillLoading = KeyboardSpeechModelLoad.stillLoading
    }

    private struct Loaded {
        let directory: URL
        let runtime: CohereNanoRuntime
    }

    private(set) var state: State = .idle
    private var loaded: Loaded?
    private var loadTask: Task<Void, Never>?
    /// Why the model isn't tried again in this process (it didn't load, or not on the Neural Engine).
    private var setAside: String?
    /// The model folder this process already saw run on the Neural Engine: a reload of the same
    /// files (after a memory warning or an engine switch) runs there too, and skips the plan check
    /// its hidden memory rise would otherwise need (12.5 s on an iPhone Duo).
    private var verifiedDirectory: URL?
    private var notedLaunch = false
    private var memoryWarnedAt: Date?
    private var isTranscribing = false
    /// Why the model goes once the transcription under way ends (nil: it stays).
    private var releaseAfterTranscription: String?
    private var lastNote = ""
    /// The keyboard will load the model once the typing model's load is done (`queueLoad`).
    private(set) var isQueued = false

    /// After a memory warning, no new load in this process for this long.
    static let reloadAfterWarning: TimeInterval = 300
    /// A load this long compiled the model for the Neural Engine (a cached one is far quicker).
    static let compilingLoad: TimeInterval = 5

    var isLoaded: Bool { loaded != nil }

    /// A load is under way (compiling for the Neural Engine, the first time).
    var isLoading: Bool { loadTask != nil }

    /// The model as a dictation sees it: loaded, loading, queued behind the typing model's load,
    /// or why not.
    var loadStatus: KeyboardSpeechModelLoad {
        if loaded != nil { return .loaded }
        if loadTask != nil { return .loading }
        if isQueued { return .queued }
        if case .unavailable(let reason) = state { return .unavailable(reason) }
        return .notLoaded
    }

    /// The keyboard holds the load back until the typing model's is done: a dictation meanwhile
    /// sees it as still loading (and may wait for it) rather than not loaded.
    func queueLoad() {
        guard loaded == nil, loadTask == nil, canTake() else { return }
        isQueued = true
    }

    /// The held-back load won't happen (the keyboard hid, or another engine was chosen).
    func cancelQueuedLoad() {
        isQueued = false
    }

    /// The keyboard hid with a load under way. After an install, the first load compiles Nano
    /// again (26–231 s on the iPhone Duo), and it carries on while the hidden keyboard's process
    /// lives. iOS may end that process before it finishes, and that isn't a load that ended the
    /// keyboard: it mustn't count toward setting the model aside (CBT-51). The next show starts
    /// the load again, so Nano comes back with ordinary use. The same goes for a transcription
    /// under way (a dictation stopped just before the keyboard hid): iOS ending the hidden
    /// keyboard mid-decode isn't a decode that ended it. One that really does still counts, since
    /// the saved recording's retry runs while the keyboard is shown.
    func keyboardWillHide() {
        if loadTask != nil {
            CohereNanoModelStore.keyboardLoadGuard()?.end(loaded: false)
        }
        if isTranscribing {
            CohereNanoModelStore.keyboardTranscriptionGuard()?.end(loaded: false)
        }
    }

    /// The keyboard is back with that load (or transcription) still under way: it counts again if
    /// it ends the keyboard.
    func keyboardWillShow() {
        if loadTask != nil {
            CohereNanoModelStore.keyboardLoadGuard()?.begin()
        }
        if isTranscribing {
            CohereNanoModelStore.keyboardTranscriptionGuard()?.begin()
        }
    }

    /// Waits up to `timeout` for a load under way (or queued) to finish. Returns whether the
    /// model is loaded then. Used when a dictation has nothing else to take it (Apple Speech's
    /// model isn't installed) and the alternative is losing what was said.
    func waitForLoad(timeout: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while loadStatus.isPending, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        return loaded != nil
    }

    /// Loaded, or loading: what `KeyboardParakeet` unloads before it loads its own model.
    var isHoldingModel: Bool { loaded != nil || loadTask != nil }

    /// This iPhone may run Cohere Nano in the keyboard (8 GB or more).
    static var isEligible: Bool { CohereNanoKeyboardPolicy.isEligible() }

    /// Whether the model is installed and marked complete in the App Group (no load).
    func isInstalled() -> Bool { CohereNanoModelStore.isInstalled() }

    /// Whether the keyboard could take a dictation with Cohere Nano once it loads.
    func canTake() -> Bool { Self.isEligible && isInstalled() }

    /// Loads the model off the main thread when this iPhone, the App Group, and the keyboard's
    /// memory allow it, unloading Parakeet first. `memoryWarned`: iOS warned this keyboard about
    /// memory since it opened.
    func warmUp(memoryWarned: Bool = false) {
        isQueued = false
        if !notedLaunch {
            notedLaunch = true
            CohereNanoModelStore.keyboardLoadGuard()?.noteLaunch()
            CohereNanoModelStore.keyboardTranscriptionGuard()?.noteLaunch()
        }
        guard Self.isEligible else {
            state = .unavailable(reason: "needs an 8 GB iPhone")
            return note("cohere-nano: needs an 8 GB iPhone")
        }
        guard let installed = CohereNanoModelStore.installed() else {
            if loaded != nil { release(reason: "removed") }
            state = .unavailable(reason: "not downloaded")
            return note("cohere-nano: not downloaded")
        }
        if let loaded, loaded.directory == installed.directory { return }
        guard loadTask == nil else { return }
        if let setAside {
            state = .unavailable(reason: setAside)
            return
        }
        guard let loads = CohereNanoModelStore.keyboardLoadGuard() else {
            state = .unavailable(reason: "no App Group")
            return note("cohere-nano: no App Group")
        }
        if loads.isSetAside {
            state = .unavailable(reason: "set aside after the keyboard closed while loading")
            return note("cohere-nano: set aside after two loads ended the keyboard")
        }
        if CohereNanoModelStore.keyboardTranscriptionGuard()?.isSetAside == true {
            state = .unavailable(reason: "set aside after the keyboard closed while transcribing")
            return note("cohere-nano: set aside after two transcriptions ended the keyboard")
        }
        if memoryWarned || memoryWarnedAt.map({ Date().timeIntervalSince($0) < Self.reloadAfterWarning }) == true {
            state = .unavailable(reason: "memory warning")
            return note("cohere-nano: not loaded after a memory warning")
        }
        let memory = Self.memory()
        guard KeyboardParakeetBudget.allowsLoad(footprint: memory.footprint, available: memory.available) else {
            state = .unavailable(reason: "short of memory")
            return note("cohere-nano: not loaded, short of memory \(memory)")
        }
        guard Self.hasNeuralEngine else {
            setAside = "no Neural Engine"
            state = .unavailable(reason: "no Neural Engine")
            return note("cohere-nano: no Neural Engine here")
        }
        if loaded != nil { release(reason: "model changed") }

        state = .loading
        KeyboardDiagnostics.log.info("cohere-nano: loading \(memory)")
        let started = Date()
        // Before iOS 27, Core ML's compute plan is asked before loading (as upstream does)
        // instead of judging from the Neural Engine memory the load leaves.
        let checksPlanFirst = ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27
        loadTask = Task { [weak self] in
            // Never beside Parakeet: it goes (a load under way included) before this model
            // loads. A load already cancelled skips this, so two loads never wait on each other.
            if !Task.isCancelled, KeyboardParakeet.shared.isHoldingModel {
                await KeyboardParakeet.shared.unload()
            }
            if Task.isCancelled { return }
            let precheckedPlan = checksPlanFirst ? await Self.plansNeuralEngine(installed.encoder) : nil
            if Task.isCancelled { return }
            if precheckedPlan == false {
                self?.finishLoad(nil, setAside: "not on the Neural Engine")
                return
            }
            let neuralBefore = Self.memory().neural
            loads.begin()
            var finishedOK = false
            defer { loads.end(loaded: finishedOK) }
            do {
                var runtime: CohereNanoRuntime? = try await Self.load(installed)
                // A cancel (a memory warning, another engine) already settled the state.
                guard let self, !Task.isCancelled else { return }
                let verdict: CohereNanoKeyboardPolicy.LoadVerdict = precheckedPlan == true || self.verifiedDirectory == installed.directory
                    ? .onNeuralEngine
                    : CohereNanoKeyboardPolicy.loadVerdict(neuralBefore: neuralBefore, neuralAfter: Self.memory().neural)
                switch verdict {
                case .onNeuralEngine:
                    break
                case .checkPlan:
                    // Released before the plan is read, so the encoder is never resident twice.
                    runtime = nil
                    guard await Self.plansNeuralEngine(installed.encoder) else {
                        guard !Task.isCancelled else { return }
                        return self.finishLoad(nil, setAside: "not on the Neural Engine")
                    }
                    guard !Task.isCancelled else { return }
                    runtime = try await Self.load(installed)
                    guard !Task.isCancelled else { return }
                }
                guard let runtime else { return }
                finishedOK = true
                self.verifiedDirectory = installed.directory
                self.finishLoad(Loaded(directory: installed.directory, runtime: runtime), started: started, neuralBefore: neuralBefore)
            } catch {
                guard let self, !Task.isCancelled else { return }
                KeyboardDiagnostics.log.error("cohere-nano: didn't load: \(error.localizedDescription) \(Self.memory())")
                self.finishLoad(nil, setAside: "didn't load")
            }
        }
    }

    private func finishLoad(_ model: Loaded?, setAside reason: String? = nil, started: Date = Date(), neuralBefore: Int = 0) {
        loadTask = nil
        guard let model else {
            let reason = reason ?? "didn't load"
            setAside = reason
            state = .unavailable(reason: reason)
            KeyboardDiagnostics.log.warning("cohere-nano: set aside (\(reason)) \(Self.memory())")
            return
        }
        loaded = model
        state = .ready
        let seconds = Date().timeIntervalSince(started)
        let after = Self.memory()
        KeyboardDiagnostics.log.info(String(
            format: "cohere-nano: loaded in %.1f s (%@) %@ neural rise %.0f MB",
            seconds, seconds >= Self.compilingLoad ? "compiled" : "cached", after.description,
            KeyboardParakeet.mb(after.neural - neuralBefore)
        ))
    }

    private nonisolated static func load(_ installed: CohereNanoModelStore.Installed) async throws -> CohereNanoRuntime {
        try await Task.detached(priority: .utility) {
            try CohereNanoRuntime(installed: installed)
        }.value
    }

    /// Transcribes `url` with the loaded model, or returns the reason it can't, for Apple Speech
    /// to take the dictation: not loaded yet, another transcription running, longer than one
    /// window, or without the room it needs. Silence gives empty text.
    func transcribe(_ url: URL, audioSeconds: Double, verbatim: Bool = false) async -> Result<Transcript, Unavailable> {
        let before = Self.memory()
        guard let loaded else {
            return .failure(Unavailable(reason: loadStatus.unavailableReason ?? "not loaded"))
        }
        guard CohereNanoModelStore.installed()?.directory == loaded.directory else {
            release(reason: "removed")
            return .failure(Unavailable(reason: "not downloaded"))
        }
        guard !isTranscribing else { return .failure(Unavailable(reason: "another transcription running")) }
        guard audioSeconds <= CohereNanoKeyboardPolicy.longestAudio else {
            return .failure(Unavailable(reason: "longer than \(Int(CohereNanoKeyboardPolicy.longestAudio)) s"))
        }
        guard KeyboardParakeetBudget.allowsTranscription(
            footprint: before.footprint, available: before.available, audioSeconds: audioSeconds
        ) else {
            return .failure(Unavailable(reason: "short of memory for \(Int(audioSeconds.rounded())) s"))
        }
        isTranscribing = true
        // Marked as running like a load (Hex #3708, as Parakeet does), in a guard of its own: a
        // decode that ends the keyboard stays marked, the next keyboard counts it, and two in a
        // row set the model aside for a day, so the recording's retry goes to Apple Speech
        // instead of ending every keyboard that tries it.
        let runs = CohereNanoModelStore.keyboardTranscriptionGuard()
        runs?.begin()
        var ranOK = false
        defer {
            runs?.end(loaded: ranOK)
            isTranscribing = false
            if let reason = releaseAfterTranscription {
                releaseAfterTranscription = nil
                release(reason: reason)
            }
        }
        let runtime = loaded.runtime
        let started = Date()
        do {
            let text = try await Task.detached(priority: .userInitiated) {
                try runtime.transcribe(audioURL: url, verbatim: verbatim)
            }.value
            ranOK = true
            let after = Self.memory()
            KeyboardDiagnostics.log.info(String(
                format: "cohere-nano: dictation transcribe=%.2f s audio=%.1f s before %@ after %@",
                Date().timeIntervalSince(started), audioSeconds, before.description, after.description
            ))
            return .success(Transcript(text: text, engine: WarmSessionEngine.cohereNano.displayName))
        } catch {
            KeyboardDiagnostics.log.error("cohere-nano: failed: \(error.localizedDescription) \(Self.memory())")
            return .failure(Unavailable(reason: "failed"))
        }
    }

    /// iOS warned the keyboard about memory: the model goes, now or once its transcription ends,
    /// and no new load starts in this process for `reloadAfterWarning`.
    func handleMemoryWarning() {
        memoryWarnedAt = Date()
        isQueued = false
        if let inFlight = loadTask {
            loadTask = nil
            inFlight.cancel()
            state = .unavailable(reason: "memory warning")
            KeyboardDiagnostics.log.warning("cohere-nano: load cancelled for a memory warning \(Self.memory())")
        }
        guard loaded != nil else { return }
        if isTranscribing {
            releaseAfterTranscription = "memory warning"
        } else {
            release(reason: "memory warning")
        }
    }

    /// Another engine is chosen: the model goes, now or once its transcription ends.
    func releaseIfUnused() {
        isQueued = false
        if let inFlight = loadTask {
            loadTask = nil
            inFlight.cancel()
            state = .idle
        }
        guard loaded != nil else { return }
        if isTranscribing {
            releaseAfterTranscription = releaseAfterTranscription ?? "another engine chosen"
        } else {
            release(reason: "another engine chosen")
        }
    }

    /// Unloads the model and waits for it to go, a load under way included (the bench between
    /// engines, and Parakeet before it loads). A transcription under way keeps its own reference
    /// until it finishes.
    func unload() async {
        isQueued = false
        let inFlight = loadTask
        inFlight?.cancel()
        loadTask = nil
        let hadModel = loaded != nil
        loaded = nil
        state = .idle
        await inFlight?.value
        guard hadModel else { return }
        KeyboardDiagnostics.log.info("cohere-nano: unloaded \(Self.memory())")
    }

    private func release(reason: String) {
        guard loaded != nil else { return }
        loaded = nil
        state = reason == "memory warning" ? .unavailable(reason: "memory warning") : .idle
        KeyboardDiagnostics.log.info("cohere-nano: released (\(reason)) \(Self.memory())")
    }

    private func note(_ message: String) {
        guard message != lastNote else { return }
        lastNote = message
        KeyboardDiagnostics.log.info(message)
    }

    // MARK: - Memory and the Neural Engine

    nonisolated static func memory() -> KeyboardParakeet.Memory { KeyboardParakeet.memory() }

    private nonisolated static var hasNeuralEngine: Bool {
        MLModel.availableComputeDevices.contains { device in
            if case .neuralEngine = device { return true }
            return false
        }
    }

    /// Whether Core ML's compute plan puts the encoder mostly on the Neural Engine.
    private nonisolated static func plansNeuralEngine(_ encoderURL: URL) async -> Bool {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        guard let plan = try? await MLComputePlan.load(contentsOf: encoderURL, configuration: config),
              case .program(let program) = plan.modelStructure else {
            return false
        }
        var neural = 0.0
        var total = 0.0
        func walk(_ block: MLModelStructure.Program.Block) {
            for operation in block.operations {
                let weight = plan.estimatedCost(of: operation)?.weight ?? 0
                total += weight
                if case .neuralEngine = plan.deviceUsage(for: operation)?.preferred {
                    neural += weight
                }
                operation.blocks.forEach(walk)
            }
        }
        program.functions.values.forEach { walk($0.block) }
        return CohereNanoKeyboardPolicy.planRunsOnNeuralEngine(neuralCost: neural, totalCost: total)
    }
}
