import AfterwordCore
import AfterwordKeyboardKit
@preconcurrency import CoreML
import Darwin
import FluidAudio
import Foundation

/// Parakeet on the Neural Engine inside the keyboard's own process, so dictation needs neither an
/// app switch nor a warm session (adapted from anomalyco/hex's `KeyboardParakeet`, MIT). It loads
/// the model Afterword downloaded into the App Group (`SharedSpeechModels`), after the keyboard's
/// first frame (`warmUp`), and keeps it while the keyboard's process lives, until a memory
/// warning. The first load in a process compiles the model for the Neural Engine (12 to 17 s on
/// an iPhone 17 Pro, upstream); dictation never waits for it: until the model is ready, or when
/// the keyboard's memory can't hold it (`KeyboardParakeetBudget`), `transcribe` says why and the
/// dictation goes to Apple Speech, which the diagnostics log and the dictation's engine name show.
/// Loading it unloads Cohere Nano first (`KeyboardCohereNano`): the keyboard never holds both. Two
/// loads or transcriptions of a variant in a row that ended the keyboard set it aside for a day
/// (`KeyboardModelLoadGuard`, Hex #3708), so a keyboard that can't hold it doesn't end on every open.
@MainActor
final class KeyboardParakeet {
    static let shared = KeyboardParakeet()

    enum State: Equatable {
        case idle
        case loading(variant: String)
        case ready(variant: String)
        case unavailable(variant: String, reason: String)
    }

    struct Transcript {
        let text: String
        let engine: String
    }

    private(set) var state: State = .idle
    private var loadTask: Task<Void, Never>?
    /// Variants that failed to load in this process; not tried again until it ends.
    private var setAside: Set<String> = []
    private var memoryWarnedAt: Date?
    private var isTranscribing = false
    /// Why the model goes once the transcription under way ends (nil: it stays).
    private var releaseAfterTranscription: String?
    private var lastNote = ""
    /// Variants whose load guard has noted this process's launch (once per variant).
    private var notedLaunch: Set<String> = []
    /// The variant the keyboard will load once the typing model's load is done (`queueLoad`).
    private(set) var queuedVariant: String?
    private lazy var store: ParakeetModelStore? = SharedSpeechModels.parakeetRoot.map {
        ParakeetModelStore(
            modelsRootURL: $0,
            log: KeyboardDiagnostics.log,
            asrConfig: ASRConfig(parallelChunkConcurrency: 1)
        )
    }

    /// After a memory warning, no new load in this process for this long.
    static let reloadAfterWarning: TimeInterval = 300
    /// A load this long compiled the model (a load Core ML compiled before takes well under 1 s).
    static let compilingLoad: TimeInterval = 5

    var loadedVariant: String? {
        if case .ready(let variant) = state { return variant }
        return nil
    }

    /// A load is under way (compiling for the Neural Engine, the first time).
    var isLoading: Bool { loadTask != nil }

    /// Loaded, or loading: what `KeyboardCohereNano` unloads before it loads its own model.
    var isHoldingModel: Bool {
        switch state {
        case .loading, .ready: true
        case .idle, .unavailable: loadTask != nil
        }
    }

    /// Whether `variant` is downloaded and marked complete in the App Group (no load).
    func isInstalled(_ variant: String) -> Bool {
        store?.isMarkedComplete(variant: variant) ?? false
    }

    /// `variant` as a dictation sees it: loaded, loading, queued behind the typing model's load,
    /// or why not.
    func loadStatus(of variant: String) -> KeyboardSpeechModelLoad {
        if loadedVariant == variant { return .loaded }
        if state == .loading(variant: variant) { return .loading }
        if queuedVariant == variant { return .queued }
        if case .unavailable(let unavailable, let why) = state, unavailable == variant { return .unavailable(why) }
        return .notLoaded
    }

    /// The keyboard holds `variant`'s load back until the typing model's is done: a dictation
    /// meanwhile sees it as still loading (and may wait for it) rather than not loaded.
    func queueLoad(variant: String) {
        guard loadedVariant != variant, state != .loading(variant: variant), !setAside.contains(variant),
              isInstalled(variant) else { return }
        queuedVariant = variant
    }

    /// The held-back load won't happen (the keyboard hid, or another engine was chosen).
    func cancelQueuedLoad() {
        queuedVariant = nil
    }

    /// Loads `variant` off the main thread when it's installed and fits the keyboard's memory.
    /// `memoryWarned`: iOS warned this keyboard about memory since it opened.
    func warmUp(variant: String, memoryWarned: Bool = false) {
        queuedVariant = nil
        guard let store else { return note("parakeet: no App Group") }
        if loadedVariant == variant || state == .loading(variant: variant) { return }
        // Another variant loaded goes now: each path below that can't load `variant` sets the
        // state to it, after which the loaded model could never be released (and Cohere Nano,
        // seeing nothing held, would load beside it).
        if loadedVariant != nil { release(reason: "model changed") }
        let loads = SharedSpeechModels.parakeetLoadGuard(variant: variant)
        let runs = SharedSpeechModels.parakeetTranscriptionGuard(variant: variant)
        if notedLaunch.insert(variant).inserted {
            loads?.noteLaunch()
            runs?.noteLaunch()
        }
        guard !setAside.contains(variant) else { return }
        guard store.isMarkedComplete(variant: variant) else {
            state = .unavailable(variant: variant, reason: "not downloaded")
            return note("parakeet: \(variant) not downloaded")
        }
        if loads?.isSetAside == true {
            state = .unavailable(variant: variant, reason: "set aside after the keyboard closed while loading")
            return note("parakeet: \(variant) set aside after two loads ended the keyboard")
        }
        if runs?.isSetAside == true {
            state = .unavailable(variant: variant, reason: "set aside after the keyboard closed while transcribing")
            return note("parakeet: \(variant) set aside after two transcriptions ended the keyboard")
        }
        if memoryWarned || memoryWarnedAt.map({ Date().timeIntervalSince($0) < Self.reloadAfterWarning }) == true {
            state = .unavailable(variant: variant, reason: "memory warning")
            return note("parakeet: \(variant) not loaded after a memory warning")
        }
        let memory = Self.memory()
        guard KeyboardParakeetBudget.allowsLoad(footprint: memory.footprint, available: memory.available) else {
            state = .unavailable(variant: variant, reason: "short of memory")
            return note("parakeet: \(variant) not loaded, short of memory \(memory)")
        }
        loadTask?.cancel()
        state = .loading(variant: variant)
        KeyboardDiagnostics.log.info("parakeet: loading \(variant) \(memory)")
        let started = Date()
        loadTask = Task { [weak self] in
            // Never beside Cohere Nano: it goes before this model loads. (A load already
            // cancelled skips this, so two loads never wait on each other.)
            if !Task.isCancelled, KeyboardCohereNano.shared.isHoldingModel {
                await KeyboardCohereNano.shared.unload()
            }
            if Task.isCancelled { return }
            // Marked as running until it returns: a load that ends the keyboard stays marked,
            // and the next keyboard counts it (`noteLaunch`).
            loads?.begin()
            var finishedOK = false
            defer { loads?.end(loaded: finishedOK) }
            do {
                try Task.checkCancellation()
                try await store.loadInstalledForDictation(variant: variant, compute: .neuralEngine)
                finishedOK = true
                let after = Self.memory()
                guard let self, !Task.isCancelled, self.memoryWarnedAt.map({ $0 < started }) ?? true else {
                    _ = await store.unloadDictationModel()
                    return
                }
                self.loadTask = nil
                let seconds = Date().timeIntervalSince(started)
                self.state = .ready(variant: variant)
                KeyboardDiagnostics.log.info(String(
                    format: "parakeet: %@ loaded in %.1f s (%@) %@ neural rise %.0f MB",
                    variant, seconds, seconds >= Self.compilingLoad ? "compiled" : "cached", after.description,
                    Self.mb(after.neural - memory.neural)
                ))
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.loadTask = nil
                self.setAside.insert(variant)
                self.state = .unavailable(variant: variant, reason: "didn't load")
                KeyboardDiagnostics.log.error("parakeet: \(variant) didn't load: \(error.localizedDescription) \(Self.memory())")
            }
        }
    }

    /// Transcribes `url` with the loaded `variant`, or returns the reason it can't, for Apple
    /// Speech to take the dictation: not loaded yet, another transcription running, too long, or
    /// without the room it needs.
    func transcribe(_ url: URL, audioSeconds: Double, variant: String) async -> Result<Transcript, Unavailable> {
        let before = Self.memory()
        guard let store, loadedVariant == variant else {
            let reason = store == nil ? "not loaded" : loadStatus(of: variant).unavailableReason ?? "not loaded"
            return .failure(Unavailable(reason: reason))
        }
        guard !isTranscribing else { return .failure(Unavailable(reason: "another transcription running")) }
        guard audioSeconds <= KeyboardParakeetBudget.longestAudio else {
            return .failure(Unavailable(reason: "longer than \(Int(KeyboardParakeetBudget.longestAudio)) s"))
        }
        guard KeyboardParakeetBudget.allowsTranscription(
            footprint: before.footprint, available: before.available, audioSeconds: audioSeconds
        ) else {
            return .failure(Unavailable(reason: "short of memory for \(Int(audioSeconds.rounded())) s"))
        }
        isTranscribing = true
        // Marked as running like a load (Hex #3708), in a guard of its own so the reload between
        // two of them can't clear the count: a transcription that ends the keyboard stays marked,
        // the next keyboard counts it, and two in a row set this variant aside for a day.
        let runs = SharedSpeechModels.parakeetTranscriptionGuard(variant: variant)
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
        let started = Date()
        do {
            let text = try await Task.detached(priority: .userInitiated) {
                var samples = try AudioConverter().resampleAudioFile(url)
                if samples.count < ParakeetModelStore.dictationMinimumSamples {
                    samples += [Float](repeating: 0, count: ParakeetModelStore.dictationMinimumSamples - samples.count)
                }
                return try await store.transcribeDictationSamples(
                    samples, locale: Locale(identifier: "en-US"), variant: variant, compute: .neuralEngine
                )
            }.value
            ranOK = true
            let after = Self.memory()
            KeyboardDiagnostics.log.info(String(
                format: "parakeet: dictation engine=%@ transcribe=%.2f s audio=%.1f s before %@ after %@",
                variant, Date().timeIntervalSince(started), audioSeconds, before.description, after.description
            ))
            return .success(Transcript(text: text, engine: ParakeetModelCatalog.shortName(for: variant)))
        } catch {
            KeyboardDiagnostics.log.error("parakeet: \(variant) failed: \(error.localizedDescription) \(Self.memory())")
            return .failure(Unavailable(reason: "failed"))
        }
    }

    struct Unavailable: Error {
        let reason: String

        /// The model is loading, or queued to (`KeyboardLocalDictation.recognize` may wait for it).
        static let stillLoading = KeyboardSpeechModelLoad.stillLoading
    }

    /// iOS warned the keyboard about memory: the model goes, now or once its transcription ends,
    /// and no new load starts in this process for `reloadAfterWarning`.
    func handleMemoryWarning() {
        memoryWarnedAt = Date()
        queuedVariant = nil
        if let inFlight = loadTask {
            loadTask = nil
            inFlight.cancel()
            if case .loading(let variant) = state {
                state = .unavailable(variant: variant, reason: "memory warning")
            }
            KeyboardDiagnostics.log.warning("parakeet: load cancelled for a memory warning \(Self.memory())")
        }
        guard loadedVariant != nil else { return }
        if isTranscribing {
            releaseAfterTranscription = "memory warning"
        } else {
            release(reason: "memory warning")
        }
    }

    /// Waits up to `timeout` for a load of `variant` under way to finish. Returns whether `variant`
    /// is loaded then. Used when a dictation has nothing else to take it (Apple Speech's model
    /// isn't installed) and the alternative is losing what was said.
    func waitForLoad(of variant: String, timeout: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while loadStatus(of: variant).isPending, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        return loadedVariant == variant
    }

    /// Another engine is chosen: the model goes, now or once its transcription ends.
    func releaseIfUnused() {
        queuedVariant = nil
        if let inFlight = loadTask {
            loadTask = nil
            inFlight.cancel()
            state = .idle
            KeyboardDiagnostics.log.info("parakeet: load cancelled, another engine chosen")
        }
        guard loadedVariant != nil else { return }
        if isTranscribing {
            releaseAfterTranscription = releaseAfterTranscription ?? "another engine chosen"
        } else {
            release(reason: "another engine chosen")
        }
    }

    /// Unloads the model and waits for it to go, a load under way included (the bench between
    /// engines, and Cohere Nano before it loads).
    func unload() async {
        queuedVariant = nil
        let inFlight = loadTask
        inFlight?.cancel()
        loadTask = nil
        state = .idle
        guard let store else { return }
        await inFlight?.value
        _ = await store.unloadDictationModel()
        KeyboardDiagnostics.log.info("parakeet: unloaded \(Self.memory())")
    }

    private func release(reason: String) {
        guard let variant = loadedVariant, let store else { return }
        state = reason == "memory warning" ? .unavailable(variant: variant, reason: "memory warning") : .idle
        Task { await store.unloadDictationModel() }
        KeyboardDiagnostics.log.info("parakeet: released \(variant) (\(reason)) \(Self.memory())")
    }

    private func note(_ message: String) {
        guard message != lastNote else { return }
        lastNote = message
        KeyboardDiagnostics.log.info(message)
    }

    // MARK: - Memory

    struct Memory: CustomStringConvertible, Sendable {
        let footprint: Int
        let available: Int
        /// The Neural Engine's memory for this process, outside the footprint iOS limits.
        let neural: Int

        var limit: Int { footprint + available }

        /// The same sample as key=value fields for a diagnostics line (`KeyboardDiagnosticsLine`).
        var fields: [(String, String?)] {
            [
                ("footprintMB", KeyboardDiagnosticsLine.megabytes(footprint)),
                ("availableMB", KeyboardDiagnosticsLine.megabytes(available)),
                ("limitMB", KeyboardDiagnosticsLine.megabytes(limit)),
                ("neuralMB", KeyboardDiagnosticsLine.megabytes(neural)),
            ]
        }

        var description: String {
            String(
                format: "[limit %.0f MB, footprint %.1f MB, available %.1f MB, neural %.0f MB]",
                KeyboardParakeet.mb(limit), KeyboardParakeet.mb(footprint),
                KeyboardParakeet.mb(available), KeyboardParakeet.mb(neural)
            )
        }
    }

    nonisolated static func memory() -> Memory {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return Memory(footprint: 0, available: os_proc_available_memory(), neural: 0) }
        return Memory(
            footprint: Int(info.phys_footprint),
            available: os_proc_available_memory(),
            neural: Int(info.ledger_tag_neural_nofootprint + info.ledger_tag_neural_nofootprint_compressed)
        )
    }

    nonisolated static func mb(_ bytes: Int) -> Double {
        Double(bytes) / Double(KeyboardParakeetBudget.megabyte)
    }
}

/// The keyboard's diagnostics log in the App Group (`Library/Application Support/diagnostics`),
/// which the containing app and a connected Mac can read. It records routes, engines, timings,
/// and memory; never dictated text.
enum KeyboardDiagnostics {
    static let log: AppLog = {
        let root = KeyboardBridge.appGroupIdentifier()
            .flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
            .map { $0.appendingPathComponent("Library/Application Support/diagnostics", isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        return AppLog(
            rootURL: root,
            filename: "keyboard.log",
            subsystem: "Afterword.Keyboard",
            category: "diagnostics",
            maxBytes: 512 * 1024
        )
    }()
}
