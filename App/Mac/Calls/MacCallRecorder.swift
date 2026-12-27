#if os(macOS)
import AfterwordCore
import Foundation
import Observation

/// Records calls: notices them (`MacCallMonitor`), offers to record or starts by itself as each app's setting says, and
/// stops when the call is over.
@MainActor
@Observable
final class MacCallRecorder {
    /// What the pill at the top of the screen shows.
    enum Prompt: Equatable {
        case offer(CallSource)
        /// A recording that started by itself.
        case started(CallSource)
    }

    /// How long an offer stays up. The menu bar goes on offering for as long as the call lasts.
    private static let offerStays: Duration = .seconds(20)
    private static let startedStays: Duration = .seconds(8)
    /// How many seconds an app plays nothing but silence before `othersAreSilent`.
    private static let silentAfter = 15

    private(set) var prompt: Prompt? {
        didSet { if prompt != oldValue { promptChanged() } }
    }
    /// The calls going on, recorded or not.
    private(set) var calls: [CallSource] = []
    /// The app being recorded is playing, and only silence has ever arrived from it: nobody has spoken yet, or macOS
    /// isn't giving Afterword the sound.
    private(set) var othersAreSilent = false

    @ObservationIgnored private unowned let store: AfterwordStore
    @ObservationIgnored private var monitor: MacCallMonitor?
    @ObservationIgnored private var panel: MacCallPromptPanel?
    @ObservationIgnored private var promptTimeout: Task<Void, Never>?
    @ObservationIgnored private var microphones: [CallSource: String] = [:]
    /// Calls already offered, refused or recorded, so each is brought up once.
    @ObservationIgnored private var handled: Set<CallSource> = []
    /// The call that began after its recording was started by hand. Its microphone is followed; stopping stays by hand.
    @ObservationIgnored private var joined: CallSource?
    @ObservationIgnored private var silentSeconds = 0

    init(store: AfterwordStore) {
        self.store = store
    }

    /// A call that could be recorded now.
    var available: CallSource? {
        store.capture.isRecording ? nil : calls.first
    }

    /// Starts watching for calls, in the one copy of Afterword that owns the library.
    func start() {
        guard monitor == nil else { return }
        monitor = MacCallMonitor { [weak self] events, calls in self?.update(events, calls) }
        watch()
    }

    private func watch() {
        monitor?.watch(Set(CallApp.allCases.filter { mode(for: $0) != .off }))
    }

    func mode(for app: CallApp) -> CallRecordingMode {
        store.settings.callRecordingMode(for: app)
    }

    func setMode(_ mode: CallRecordingMode, for app: CallApp) {
        store.settings.setCallRecordingMode(mode, for: app)
        watch()
    }

    // MARK: - Recording

    /// Records the call going on, or without one whatever this Mac hears and plays until it is stopped by hand.
    @discardableResult
    func record(_ source: CallSource? = nil, continuationOf: UUID? = nil) async -> Bool {
        if let source { handled.insert(source) }
        prompt = nil
        // The recording before this one is still being saved.
        while store.capture.isTransitioning { try? await Task.sleep(for: .milliseconds(200)) }
        guard !store.capture.isRecording, source.map({ calls.contains($0) }) ?? true else { return false }
        silentSeconds = 0
        othersAreSilent = false
        let call = CallCaptureRequest(source: source, microphoneUID: source.flatMap { microphones[$0] })
        guard await store.startRecording(continuationOf: continuationOf, call: call) else { return false }
        // It ended while the recording was starting.
        if let source, !calls.contains(source) {
            await store.stopRecording()
            return false
        }
        reconcileActiveCall()
        return true
    }

    func recordAlways(_ source: CallSource) async {
        setMode(.auto, for: source.app)
        await record(source)
    }

    func dismissPrompt() {
        prompt = nil
    }

    /// Stops the recording that started by itself and moves it to Trash.
    func discard() async {
        prompt = nil
        guard store.capture.activeCall != nil, let id = store.capture.activeRecordingID else { return }
        await store.stopRecording()
        await store.trashRecordings(ids: [id])
    }

    /// Recording something else instead: the offer is answered. If a manual source-less call recording started while a
    /// call was already detected (for example during a first-run microphone permission prompt), link it immediately.
    func recordingStarted() {
        prompt = nil
        reconcileActiveCall()
    }

    private func reconcileActiveCall() {
        guard let active = store.capture.activeCall, active.source == nil, joined == nil,
              let existing = calls.first else { return }
        joined = existing
        handled.insert(existing)
        if let microphone = microphones[existing] {
            store.capture.followCallMicrophone(uid: microphone)
        }
    }

    /// A recording ended, however it did: a call that began meanwhile can be offered now.
    func recordingEnded() {
        if case .started = prompt { prompt = nil }
        othersAreSilent = false
        joined = nil
        for source in calls { consider(source) }
    }

    // MARK: - Calls coming and going

    private func update(_ events: [CallDetector.Event], _ current: [MacCallMonitor.Call]) {
        let sources = current.map(\.source)
        if sources != calls { calls = sources }
        microphones = Dictionary(uniqueKeysWithValues: current.compactMap { call in call.microphoneUID.map { (call.source, $0) } })

        for event in events {
            switch event {
            case .began(let source):
                store.log.info("\(source.name) call began")
                consider(source)
            case .ended(let source):
                store.log.info("\(source.name) call ended")
                handled.remove(source)
                if joined == source { joined = nil }
                if prompt == .offer(source) { prompt = nil }
                if store.capture.activeCall?.source == source { Task { await store.stopRecording() } }
            }
        }

        reconcileActiveCall()
        guard let active = store.capture.activeCall, let recorded = active.source ?? joined,
              let call = current.first(where: { $0.source == recorded }) else { return }
        // Muted, some apps let go of the microphone: stay on it, they come back to it.
        if let microphone = call.microphoneUID { store.capture.followCallMicrophone(uid: microphone) }
        let hasHeardOthers = store.capture.currentCallLevels()?.hasHeardOthers ?? true
        silentSeconds = hasHeardOthers ? 0 : silentSeconds + (call.isPlaying ? 1 : 0)
        if othersAreSilent != (silentSeconds >= Self.silentAfter) { othersAreSilent.toggle() }
    }

    private func consider(_ source: CallSource) {
        if let active = store.capture.activeCall, active.source == nil, joined == nil {
            // Record a Call was pressed before joining: this is the call it is for.
            joined = source
            handled.insert(source)
        }
        guard !store.capture.isRecording, !handled.contains(source) else { return }
        handled.insert(source)
        switch mode(for: source.app) {
        case .auto: Task { if await record(source) { prompt = .started(source) } }
        case .ask: prompt = .offer(source)
        case .off: break
        }
    }

    private func promptChanged() {
        promptTimeout?.cancel()
        guard let prompt else {
            panel?.hide()
            return
        }
        let panel = self.panel ?? MacCallPromptPanel(calls: self)
        self.panel = panel
        panel.show(prompt)
        let stays = if case .offer = prompt { Self.offerStays } else { Self.startedStays }
        promptTimeout = Task { [weak self] in
            try? await Task.sleep(for: stays)
            if !Task.isCancelled { self?.prompt = nil }
        }
    }
}

extension AfterwordSettings {
    /// Ask, until something else is chosen.
    func callRecordingMode(for app: CallApp) -> CallRecordingMode {
        callRecordingModes[app.rawValue].flatMap(CallRecordingMode.init(rawValue:)) ?? .ask
    }

    func setCallRecordingMode(_ mode: CallRecordingMode, for app: CallApp) {
        callRecordingModes[app.rawValue] = mode.rawValue
    }
}
#endif
