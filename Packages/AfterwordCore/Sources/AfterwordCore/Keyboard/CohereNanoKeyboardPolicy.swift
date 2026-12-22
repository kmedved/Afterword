import Foundation

/// Where Cohere Transcribe 2.0 Nano may run for keyboard dictation, kept free of Core ML so it is
/// unit-tested. Numbers from upstream measurements (anomalyco/hex, MIT): the 35 s `int8` encoder
/// and decoder sit on the Neural Engine, outside the keyboard's memory limit, but loading them
/// spikes the keyboard's own footprint, which only 8 GB iPhones absorb (6 GB iPhones give the
/// keyboard 131 MB). `KeyboardParakeetBudget` decides each load; `allowsTranscription` each
/// transcription.
public enum CohereNanoKeyboardPolicy {
    /// 8 GB iPhones report a little under 8 × 10⁹ bytes; 6 GB ones about 6 × 10⁹.
    public static let minimumPhysicalMemory: UInt64 = 7_000_000_000
    /// One encoder window. `CohereNanoRunner` streams a recording from its file one window at a
    /// time, so a dictation of any length holds at most one window's audio: the keyboard gives
    /// Cohere Nano multi-minute dictations too, with the room a 35 s one needs.
    public static let windowSeconds: TimeInterval = 35
    /// Room the containing app needs to load the model for a warm-session dictation (1,000 MiB).
    /// 0 (a process iOS sets no limit for) passes.
    public static let appLoadHeadroom: UInt64 = 1_000 << 20
    /// A load that raised the process's Neural Engine memory by this much ran there.
    public static let neuralEngineEvidence = 100 * 1_048_576

    /// Whether this iPhone may run Cohere Nano in the keyboard (and offers it in Settings).
    public static func isEligible(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool {
        physicalMemory >= minimumPhysicalMemory
    }

    /// Keyboard dictation's default engine, from the keyboard bench on a physical iPhone Duo
    /// (docs/DECISIONS.md §10): Cohere Nano where it runs (lowest word error rate, best in
    /// noise and on names and terms), else Parakeet (V2). Until the model is downloaded and
    /// loaded, the keyboard dictates with Apple Speech; Afterword downloads it on Wi-Fi.
    public static func recommendedEngine(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> WarmSessionEngine {
        isEligible(physicalMemory: physicalMemory) ? .cohereNano : .parakeet
    }

    /// The engines Settings offers: Cohere Nano only on eligible iPhones, unless it is already
    /// chosen (so the picker always shows the current choice).
    public static func offeredEngines(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
        selected: WarmSessionEngine? = nil
    ) -> [WarmSessionEngine] {
        WarmSessionEngine.allCases.filter { engine in
            engine != .cohereNano || isEligible(physicalMemory: physicalMemory) || selected == .cohereNano
        }
    }

    /// Room a transcription of `audioSeconds` needs: Parakeet's measured rise and margin
    /// (`KeyboardParakeetBudget.transcribeHeadroom`) plus the audio's cost, charged for at most one
    /// window (41.5 MB at most).
    public static func transcribeHeadroom(audioSeconds: Double) -> Int {
        KeyboardParakeetBudget.transcribeHeadroom(audioSeconds: min(max(0, audioSeconds), windowSeconds))
    }

    /// Whether Cohere Nano may transcribe `audioSeconds` of audio now, whatever its length: only
    /// a keyboard short of room (or under a smaller limit than Parakeet loads under) sends the
    /// dictation to Apple Speech. `available` 0 is a process iOS sets no limit for: it may.
    public static func allowsTranscription(footprint: Int, available: Int, audioSeconds: Double) -> Bool {
        guard available > 0 else { return true }
        return footprint + available >= KeyboardParakeetBudget.requiredLimit
            && available >= transcribeHeadroom(audioSeconds: audioSeconds)
    }

    public static func hasRoomToLoadInApp(available: UInt64) -> Bool {
        available == 0 || available >= appLoadHeadroom
    }

    public enum LoadVerdict: Equatable, Sendable {
        case onNeuralEngine
        /// No rise to go by: ask Core ML's compute plan instead.
        case checkPlan
    }

    /// Whether a finished load ran on the Neural Engine, from the process's Neural Engine memory
    /// before and after it. A model that fell back to the CPU would hold its weights inside the
    /// keyboard's limit and transcribe far slower, so it is never used there. Without a rise —
    /// iOS reported no Neural Engine memory, or a reload after an unload in the same process,
    /// where the earlier load's Neural Engine memory hides it (measured on an iPhone Duo: the
    /// reload's reading fell) — Core ML's plan decides.
    public static func loadVerdict(neuralBefore: Int, neuralAfter: Int) -> LoadVerdict {
        neuralAfter - neuralBefore >= neuralEngineEvidence ? .onNeuralEngine : .checkPlan
    }

    /// Core ML's plan puts at least half of the encoder's estimated cost on the Neural Engine.
    public static func planRunsOnNeuralEngine(neuralCost: Double, totalCost: Double) -> Bool {
        totalCost > 0 && neuralCost / totalCost >= 0.5
    }
}

/// The keyboard's Automatic engine (CBT-86), like the Mac's: the best engine already installed for
/// this iPhone, so a dictation never waits on a download, and the best one to download on Wi-Fi.
public enum KeyboardAutomaticEngine {
    public struct Choice: Equatable, Sendable {
        public var engine: WarmSessionEngine
        public var parakeetVariant: String

        public init(engine: WarmSessionEngine, parakeetVariant: String) {
            self.engine = engine
            self.parakeetVariant = parakeetVariant
        }
    }

    /// What Automatic downloads on an unmetered network: Cohere Nano where the keyboard can hold it
    /// (the keyboard bench's best, docs/DECISIONS.md §10), else Parakeet's keyboard default.
    public static func target(nanoEligible: Bool) -> Choice {
        Choice(engine: nanoEligible ? .cohereNano : .parakeet, parakeetVariant: ParakeetModelCatalog.keyboardDefault)
    }

    /// Cohere Nano when it can run here and is installed; else an installed Parakeet (the one
    /// already chosen, then the keyboard default, then the catalog's first installed); else
    /// Apple Speech, until a download finishes.
    public static func resolve(
        nanoEligible: Bool,
        nanoInstalled: Bool,
        installedParakeet: Set<String>,
        preferredParakeet: String
    ) -> Choice {
        if nanoEligible, nanoInstalled { return Choice(engine: .cohereNano, parakeetVariant: preferredParakeet) }
        let ordered = [preferredParakeet, ParakeetModelCatalog.keyboardDefault] + ParakeetModelCatalog.presets.map(\.id)
        if let variant = ordered.first(where: installedParakeet.contains) {
            return Choice(engine: .parakeet, parakeetVariant: variant)
        }
        return Choice(engine: .appleSpeech, parakeetVariant: preferredParakeet)
    }
}
