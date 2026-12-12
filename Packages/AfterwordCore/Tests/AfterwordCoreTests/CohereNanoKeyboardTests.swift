import Foundation
import Testing
@testable import AfterwordCore

@Suite("Cohere Nano Keyboard Policy")
struct CohereNanoKeyboardPolicyTests {
    @Test("Only 8 GB iPhones run Cohere Nano in the keyboard and see it in Settings")
    func hardwareGate() {
        let eightGB: UInt64 = 7_999_000_000
        let sixGB: UInt64 = 5_900_000_000
        #expect(CohereNanoKeyboardPolicy.isEligible(physicalMemory: eightGB))
        #expect(CohereNanoKeyboardPolicy.isEligible(physicalMemory: 7_000_000_000))
        #expect(!CohereNanoKeyboardPolicy.isEligible(physicalMemory: 6_999_999_999))
        #expect(!CohereNanoKeyboardPolicy.isEligible(physicalMemory: sixGB))

        #expect(CohereNanoKeyboardPolicy.offeredEngines(physicalMemory: eightGB) == [.appleSpeech, .parakeet, .cohereNano])
        #expect(CohereNanoKeyboardPolicy.offeredEngines(physicalMemory: sixGB, selected: .parakeet) == [.appleSpeech, .parakeet])
        // A choice already made stays visible in the picker, so it can be changed.
        #expect(CohereNanoKeyboardPolicy.offeredEngines(physicalMemory: sixGB, selected: .cohereNano) == [.appleSpeech, .parakeet, .cohereNano])
    }

    @Test("The keyboard takes one 35 s window; the app needs 1,000 MiB to load")
    func limits() {
        #expect(CohereNanoKeyboardPolicy.longestAudio == 35)
        #expect(CohereNanoKeyboardPolicy.hasRoomToLoadInApp(available: 0))
        #expect(CohereNanoKeyboardPolicy.hasRoomToLoadInApp(available: 1_000 << 20))
        #expect(!CohereNanoKeyboardPolicy.hasRoomToLoadInApp(available: (1_000 << 20) - 1))
    }

    @Test("A load counts as on the Neural Engine from its memory rise, else from Core ML's plan")
    func neuralEngineEvidence() {
        let mb = 1_048_576
        #expect(CohereNanoKeyboardPolicy.loadVerdict(neuralBefore: 10 * mb, neuralAfter: 300 * mb) == .onNeuralEngine)
        #expect(CohereNanoKeyboardPolicy.loadVerdict(neuralBefore: 0, neuralAfter: 100 * mb) == .onNeuralEngine)
        #expect(CohereNanoKeyboardPolicy.loadVerdict(neuralBefore: 0, neuralAfter: 0) == .checkPlan)
        // A reload in the same process: the earlier load's Neural Engine memory hides the rise.
        #expect(CohereNanoKeyboardPolicy.loadVerdict(neuralBefore: 641 * mb, neuralAfter: 426 * mb) == .checkPlan)
        #expect(CohereNanoKeyboardPolicy.loadVerdict(neuralBefore: 50 * mb, neuralAfter: 60 * mb) == .checkPlan)

        #expect(CohereNanoKeyboardPolicy.planRunsOnNeuralEngine(neuralCost: 0.5, totalCost: 1))
        #expect(!CohereNanoKeyboardPolicy.planRunsOnNeuralEngine(neuralCost: 0.49, totalCost: 1))
        #expect(!CohereNanoKeyboardPolicy.planRunsOnNeuralEngine(neuralCost: 0, totalCost: 0))
    }

    @Test("Engine choices round-trip, and an older keyboard reading Cohere Nano falls back to the default")
    func engineCoding() throws {
        var preferences = KeyboardPreferences.default
        preferences.warmEngine = .cohereNano
        let data = try JSONEncoder().encode(preferences)
        #expect(try JSONDecoder().decode(KeyboardPreferences.self, from: data).warmEngine == .cohereNano)
        #expect(WarmSessionEngine.cohereNano.displayName == "Cohere Nano")
        let unknown = try JSONDecoder().decode(KeyboardPreferences.self, from: Data(#"{"warmEngine":"cohereNanoV9"}"#.utf8))
        #expect(unknown.warmEngine == CohereNanoKeyboardPolicy.recommendedEngine())
        #expect(CohereNanoKeyboardPolicy.recommendedEngine(physicalMemory: 12_000_000_000) == .cohereNano)
        #expect(CohereNanoKeyboardPolicy.recommendedEngine(physicalMemory: 6_000_000_000) == .parakeet)
    }
}

@Suite("Keyboard Model Load Guard")
struct KeyboardModelLoadGuardTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "KeyboardModelLoadGuardTests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    @Test("Two loads in a row that ended the process set the model aside for a day, on this build only")
    func crashLoop() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var clock = Date(timeIntervalSince1970: 1_000_000)
        func guardFor(build: String = "7") -> KeyboardModelLoadGuard {
            KeyboardModelLoadGuard(model: "keyboardCohereNano", defaults: defaults, build: build, now: { clock })
        }

        // First process: the load starts and the process ends mid-load.
        guardFor().noteLaunch()
        guardFor().begin()
        // Second process notes one interruption; not set aside yet.
        guardFor().noteLaunch()
        #expect(!guardFor().isSetAside)
        guardFor().begin()
        // Third process notes the second in a row.
        guardFor().noteLaunch()
        #expect(guardFor().isSetAside)
        #expect(!guardFor(build: "8").isSetAside)

        clock = clock.addingTimeInterval(KeyboardModelLoadGuard.setAsideDuration + 1)
        #expect(!guardFor().isSetAside)
    }

    @Test("A load that finished clears earlier interruptions; forget clears a set-aside")
    func recovery() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let loads = KeyboardModelLoadGuard(model: "m", defaults: defaults, build: "1")

        loads.begin()
        loads.noteLaunch()  // one interruption
        loads.begin()
        loads.end(loaded: true)
        loads.begin()
        loads.noteLaunch()  // counted from zero again
        #expect(!loads.isSetAside)

        loads.begin()
        loads.end(loaded: false)
        loads.noteLaunch()  // a load that returned is never an interruption
        #expect(!loads.isSetAside)

        loads.setAside()
        #expect(loads.isSetAside)
        loads.forget()
        #expect(!loads.isSetAside)
    }
}

@Suite("Keyboard Parakeet Transcription Guard")
struct KeyboardParakeetTranscriptionGuardTests {
    /// Hex #3708: two transcriptions in a row that ended the keyboard set the variant aside, even
    /// with a load that finished between them (each keyboard reloads the model before it
    /// transcribes, and a finished load clears only its own record).
    @Test("Transcriptions that ended the keyboard set the variant aside across reloads")
    func transcriptionsCount() {
        let suite = "KeyboardParakeetTranscriptionGuardTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let loads = KeyboardModelLoadGuard(model: "keyboardParakeet.v2", defaults: defaults, build: "1")
        let runs = KeyboardModelLoadGuard(model: "keyboardParakeet.v2.transcription", defaults: defaults, build: "1")
        func launch() {
            loads.noteLaunch()
            runs.noteLaunch()
        }

        launch()
        loads.begin()
        loads.end(loaded: true)
        runs.begin()  // the first transcription ends the keyboard
        launch()
        #expect(!runs.isSetAside)
        loads.begin()
        loads.end(loaded: true)  // the reload finishes: it must not clear the count
        runs.begin()
        runs.end(loaded: false)  // one that failed but returned is no interruption
        runs.begin()  // the next transcription ends the keyboard again
        launch()
        #expect(runs.isSetAside)
        #expect(!loads.isSetAside)
    }
}

@Suite("Keyboard Capture Availability (Lockdown Mode)")
struct KeyboardCaptureAvailabilityTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "KeyboardCaptureAvailabilityTests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    @Test("A capture that reports either WebKit API missing is unavailable")
    func capability() {
        #expect(KeyboardWebCaptureCapability(hasGetUserMedia: false, hasAudioContext: false).isUnavailable)
        #expect(KeyboardWebCaptureCapability(hasGetUserMedia: false, hasAudioContext: true).isUnavailable)
        #expect(KeyboardWebCaptureCapability(hasGetUserMedia: true, hasAudioContext: false).isUnavailable)
        #expect(!KeyboardWebCaptureCapability.available.isUnavailable)
    }

    @Test("The verdict is kept in the App Group for this iOS version only, and reports when it flips")
    func verdict() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = KeyboardCaptureAvailability(defaults: defaults)
        #expect(!store.isUnavailable, "nothing recorded yet: unknown, so the keyboard tries")

        let lockdown = KeyboardWebCaptureCapability(hasGetUserMedia: false, hasAudioContext: false)
        #expect(store.record(lockdown), "known available → blocked is a change")
        #expect(KeyboardCaptureAvailability(defaults: defaults).isUnavailable)
        #expect(defaults.object(forKey: KeyboardCaptureAvailability.availableKey) as? Bool == false)
        #expect(defaults.string(forKey: KeyboardCaptureAvailability.checkedOnKey) == KeyboardCaptureAvailability.osVersion)
        #expect(!store.record(lockdown), "the same verdict again changes nothing")

        #expect(store.record(.available), "a page that finds the microphone again lifts it")
        #expect(!KeyboardCaptureAvailability(defaults: defaults).isUnavailable)
        #expect(!store.record(.available))

        store.record(lockdown, osVersion: "25.0")
        #expect(!KeyboardCaptureAvailability(defaults: defaults).isUnavailable, "another iOS version's verdict is stale")

        store.record(lockdown)
        store.forget()
        #expect(!KeyboardCaptureAvailability(defaults: defaults).isUnavailable)
        #expect(!KeyboardCaptureAvailability(defaults: nil).isUnavailable, "no App Group: never assume Lockdown Mode")
        #expect(!KeyboardCaptureAvailability(defaults: nil).record(lockdown))
    }
}
