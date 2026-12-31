import AfterwordCore
import AfterwordKeyboardKit
import AVFAudio
import Foundation
import UIKit
import os

/// In-keyboard dictation (iOS 26+): the hidden web view opens the microphone on the Dictate
/// key's touch-down so the first words aren't lost, the tap commits it, and Stop transcribes
/// the temporary WAV (with Parakeet or Cohere Nano in the keyboard when that's the engine and
/// it's loaded, `KeyboardParakeet` / `KeyboardCohereNano`, else `KeyboardSpeechEngine`), formats
/// it with the chosen style, and hands the text to the controller, which types it, or holds it
/// for the next keyboard if this one hid.
/// Each step checks `os_proc_available_memory()` first (`KeyboardMemoryGuard`); short headroom
/// reports `.blocked(.memory)` so the controller can offer Afterword's warm session instead.
/// A recording is never lost to a model that isn't ready, or to iOS ending the keyboard: it's
/// saved as a `KeyboardPendingRecording` as it starts, a dictation with nothing else to take it
/// waits for the chosen model to finish loading, and one no engine could transcribe (or that iOS
/// ended the keyboard during) is transcribed by the next keyboard
/// (`KeyboardPendingRecordingStore`). Its WAV goes only once its text is typed, or held and read
/// back from the App Group.
/// Apple Speech (only when its model is already installed, and with room to spare) shows the words
/// in the recording panel as they're said; the chosen engine still transcribes the whole recording
/// on Done (`KeyboardLivePreview`).
@MainActor
final class KeyboardLocalDictation {
    enum Phase: Equatable {
        /// No capture.
        case idle
        /// The microphone is opening from a touch-down; not yet a dictation.
        case arming
        /// Tapped: waiting for the microphone.
        case starting
        case recording
        /// Stop tapped: the page flushes its last buffer, then the WAV is transcribed.
        case transcribing
    }

    enum Outcome: Equatable {
        case text(String, style: DictationStyle)
        /// Voice Edit Mode rewrite replacing `replacing` verbatim when that selection still matches.
        case edit(String, replacing: String, style: DictationStyle)
        case nothingHeard
        case blocked(KeyboardDictationBlock)
        case failed(String)
    }

    /// Longest in-keyboard dictation; Stop happens by itself after this.
    static let maxDuration: TimeInterval = 10 * 60
    /// Shorter captures than this hold no words.
    static let minDuration: TimeInterval = 0.3
    /// How long Stop waits for the page's "stopped" (its last buffer, and every chunk it still
    /// held) before transcribing what arrived; it waits on while chunks are still arriving.
    static let flushWait: TimeInterval = 1.5
    /// The longest Stop waits for chunks still arriving.
    static let maxFlushWait: TimeInterval = 5
    /// As the keyboard hides mid-dictation, its record is updated at once and its WAV closed this
    /// soon after, so a screen lock or an app switch that ends the keyboard can't lose it.
    static let hideFlushDeadline: TimeInterval = 0.1
    /// The strip's notice for a dictation whose capture lost audio to an interruption (another
    /// app's audio, a call, a failed write): the text may miss words.
    static let interruptionNotice = KeyboardFallbackNotice(
        title: "Audio was interrupted",
        detail: "Check the text or dictate again"
    )

    var onPhaseChange: ((Phase) -> Void)?
    /// Input loudness in dBFS while recording.
    var onLoudness: ((Float) -> Void)?
    /// Delivers a finished dictation. For `.text`, returns true when the text was typed into its
    /// field; false leaves it to be held (written to the App Group and read back before its audio
    /// goes) and offered as Paste dictation.
    var onOutcome: ((Outcome) -> Bool)?
    /// A dictation was transcribed by another engine than the one chosen: the strip says which
    /// ("Dictated with Apple Speech" over "Cohere Nano isn't ready yet"), so a fallback is never silent.
    var onFallback: ((KeyboardFallbackNotice) -> Void)?
    /// The live preview's words (nil: the waveform alone).
    var onLivePreview: ((String?) -> Void)?
    /// Where a finished dictation's text is held when no keyboard is left to type it, and the
    /// field it was started in. Captured when transcription starts, so the text survives the
    /// controller going away mid-transcription.
    var heldDictationBridge: () -> KeyboardBridge? = { nil }
    var jobDocument: UUID?
    /// True while `onOutcome` runs if capture ended early / was interrupted (incomplete audio).
    private(set) var lastCaptureWasInterrupted = false
    /// Set by `onOutcome` when untyped text must be offered as Paste dictation without auto-inserting
    /// back into the same document (e.g. a cancelled/invalidated armed T3 Tabs hold).
    var holdWithoutAutoInsert = false
    /// The microphone couldn't open in the keyboard (permission, or the page failed).
    var onCaptureUnavailable: (() -> Void)?
    /// The page's probe changed the kept Lockdown Mode verdict (`captureAvailability`).
    var onCaptureAvailabilityChange: (() -> Void)?
    /// The effective engine and formatting preferences, captured when the dictation stops.
    var preferences: () -> KeyboardPreferences = { .default }
    /// The typing model's state as the diagnostics log names it ("loaded", "off", ...).
    var typingModelState: () -> String = { "off" }
    /// Whether the keyboard view controller is still visible on screen. When false (app switch or
    /// screen lock), LLM cleanup is skipped so `KeyboardHeldDictation` persists before iOS suspends
    /// the extension.
    var isKeyboardShown: @MainActor @Sendable () -> Bool = { true }

    private(set) var phase: Phase = .idle {
        didSet { if phase != oldValue { onPhaseChange?(phase) } }
    }
    private weak var hostView: UIView?
    private var capture: KeyboardWebCapture?
    private var pcm: KeyboardPCMFile?
    private var isCommitted = false
    private var style: DictationStyle = .clean
    /// Its field leaves dictation as heard (`KeyboardFieldPolicy.blocksTextCleanup`): no cleanup, and nothing to the hub.
    private var isSearchOrURLField = false
    /// Nothing of this dictation is kept (diagnostics, training): its field failed
    /// `KeyboardCapturePolicy` when it started.
    private var blocksCapture = true
    /// It started in Afterword's Private section (`KeyboardPrivateField`): private for good. Transcribed and cleaned up
    /// on this iPhone only (`dictationPreferences`), and nothing of it is kept.
    private var isPrivate = false
    /// Set by the controller as this dictation finishes: it's still in the field it started in,
    /// whose traits still pass `KeyboardCapturePolicy`. Otherwise diagnostics and training keep
    /// nothing of it (the field may have become a code or card field while it was spoken).
    var finishedFieldAllowsCapture = false
    private var fieldTraits: String?
    /// The field's text on each side of the cursor as this dictation started, for its cleanup.
    private var textAround: (before: String?, after: String?)
    /// Currently selected text when Select-to-Rewrite Edit Mode is active (nil in literal/secure fields).
    private var selectedText: String?
    #if AFTERWORD_OWNER_BUILD
    /// How this dictation's text left the keyboard, for Training Capture. Nil: not kept. The controller
    /// decides as it types or holds it, once its field passes the privacy check again; with the
    /// controller gone, it's held.
    var trainingDelivery: KeyboardTrainingDelivery?
    /// A dictation typed as it was said was kept for training: the controller follows what becomes of it.
    var onTrainingKept: ((TrainingDictationRecord) -> Void)?
    /// This dictation on its way to the hub while it's spoken, from its tap until the transcription task takes it.
    private var hubStream: HubStreamingSession?
    /// What was heard between the touch-down and the tap: nothing goes to the hub before the tap.
    private var armedAudio = Data()
    #endif
    private var stopFallback: DispatchWorkItem?
    /// Holds this dictation alive from Stop until `finishCapture` hands its WAV to the
    /// transcription task, so a keyboard controller going away mid-flush never drops it.
    private var retainedThroughFlush: KeyboardLocalDictation?
    /// Bridge captured at Stop so `finishCapture` can still hold the transcript if the controller
    /// deallocates during the stop flush.
    private var retainedBridge: KeyboardBridge?
    private var durationLimit: DispatchWorkItem?
    private var transcription: Task<Void, Never>?
    /// `finishCapture` ran for this dictation (a page's "stopped" and the fallback both call it).
    private var isFinishing = false
    /// The loudest sample this dictation captured (0...1), for the diagnostics log.
    private var capturePeak: Float = 0
    private var stopped: KeyboardDictationStop?
    /// When Stop was tapped for the latest dictation (its Stop-to-field time in the log).
    var lastStoppedAt: ContinuousClock.Instant? { stopped?.at }
    /// This capture's numbered chunks: whether every one the page made reached the WAV.
    private var chunks = KeyboardCaptureChunkLedger()
    /// The capture itself ended the dictation mid-recording (it failed, or its process ended):
    /// whatever was said after that is lost.
    private var captureEndedEarly = false
    /// When the latest chunk arrived (Stop waits on while they still do).
    private var lastChunkAt: ContinuousClock.Instant?
    /// The record saved as this dictation started recording (`checkpoint`), reused as it finishes.
    private var checkpointRecord: KeyboardPendingRecording?
    /// The capture's sample rate, once the page has started.
    private var captureSampleRate: Double?
    /// Active microphone label reported by WebKit `MediaStreamTrack.label`, when exposed.
    private var captureDeviceName: String?
    /// Mic Calibration's sentence when this dictation was pressed (CBT-75).
    private var calibration: MicCalibrationSession?
    /// Separate the first packet from the first nonzero sample in that stream. Bluetooth
    /// startup padding can last longer than a packet.
    private var armedAt: ContinuousClock.Instant?
    private var armedWallMs: Double?
    private var committedAt: ContinuousClock.Instant?
    private var firstPacketAt: ContinuousClock.Instant?
    private var firstAudioAt: ContinuousClock.Instant?
    private var notifiedSilentStopReady = false
    private var inputInterrupted = false
    private var linkStalled = false
    private var pageWasReady = false
    private var microphone = KeyboardMicrophoneSetting.choose(headset: nil)
    private var startRoute: KeyboardWebCapture.RouteInfo?
    private var startLogged = false
    private var livePreview = KeyboardLivePreview()
    /// The live preview's recognizer (`KeyboardLiveSpeechPreview`, iOS 26+).
    private var liveSpeech: AnyObject?
    private var livePreviewCheck: Task<Void, Never>?
    private var livePreviewChunks = 0
    /// The idle headset preference is set here, off the main thread, so a press never waits on it.
    private static let audioSessionQueue = DispatchQueue(label: "com.afterword.keyboard.audio-session", qos: .userInitiated)
    nonisolated(unsafe) private var routeChangeObserver: NSObjectProtocol?

    init(hostView: UIView) {
        self.hostView = hostView
        // Key haptics keep working while the microphone is open.
        try? AVAudioSession.sharedInstance().setAllowHapticsAndSystemSoundsDuringRecording(true)
        // A headset connected or gone while idle: the next press finds its preference already set.
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            // The refresh's own `setCategory` reports a category change: answering it would loop.
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard reason != AVAudioSession.RouteChangeReason.categoryChange.rawValue else { return }
            MainActor.assumeIsolated { self?.refreshBluetoothSession() }
        }
    }

    deinit {
        if let routeChangeObserver { NotificationCenter.default.removeObserver(routeChangeObserver) }
    }

    /// The Simulator runs extensions without a jetsam limit and reports zero headroom; on a
    /// device zero means the limit is reached.
    static var allowsZeroHeadroom: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    static func memoryDecision(for phase: KeyboardMemoryGuard.Phase) -> KeyboardMemoryGuard.Decision {
        KeyboardMemoryGuard.evaluate(available: memoryHeadroom, phase: phase, allowZeroAsUnlimited: allowsZeroHeadroom)
    }

    /// A dictation is under way (armed by a touch-down, or committed).
    var isActive: Bool { phase != .idle }

    /// Started and committed: the keyboard shows it.
    var isVisible: Bool { isCommitted && phase != .idle }

    /// Recording, and the microphone has sent its first sound: the keyboard says it's recording only now. A stream opens
    /// with up to a quarter second of zeros, and words said over them are lost (CBT-151). Everything is kept from the
    /// first packet all the same, and Stop, Cancel and the length limit follow `phase`, so a microphone that sends only
    /// silence still ends as any other dictation.
    var isHearing: Bool { phase == .recording && firstAudioAt != nil }

    /// Recording is committed, still receiving pure zeros past normal startup warmup (e.g. a muted microphone), so the
    /// user can tap Done to stop while the waveform stays in its waiting pulse.
    var canStopBeforeSound: Bool {
        guard phase == .recording, firstAudioAt == nil, let pcm else { return false }
        return Double(pcm.frames) / max(1, pcm.sampleRate) >= 1.0
    }

    static var memoryHeadroom: UInt64 { UInt64(os_proc_available_memory()) }

    /// Whether `bytes` are free before iOS ends the keyboard.
    static func hasHeadroom(_ bytes: UInt64) -> Bool {
        let available = memoryHeadroom
        return available >= bytes || (allowsZeroHeadroom && available == 0)
    }

    /// The memory guard's decision for starting a capture now: a web view already made needs less.
    var captureMemory: KeyboardMemoryGuard.Decision {
        Self.memoryDecision(for: capture == nil ? .coldCapture : .warmCapture)
    }

    /// `preferences` as this dictation may use them.
    private func dictationPreferences() -> KeyboardPreferences {
        isPrivate ? preferences().onThisDeviceOnly : preferences()
    }

    #if AFTERWORD_OWNER_BUILD
    private var handheldReceipt: KeyboardHandheld.Receipt?

    /// The R1 has already captured and authenticated this entire clip. Use the
    /// keyboard's regular engines, recovery, cleanup, insertion and training
    /// without arming the iPhone microphone. The controller owns any T3 hold.
    func receiveHandheld(
        _ audio: Data, style: DictationStyle, field: String,
        around: (before: String?, after: String?), receipt: @escaping KeyboardHandheld.Receipt
    ) -> Bool {
        guard phase == .idle, !KeyboardPrivateField.isOn, isKeyboardShown(), heldDictationBridge() != nil else { return false }
        let rate = Double(HandheldProtocol.sampleRate)
        guard Double(audio.count / 2) / rate >= Self.minDuration else { receipt(.empty); return true }
        let url = KeyboardCaptureFiles.makeURL(isPrivate: false)
        KeyboardCaptureFiles.protect(url)
        guard let file = try? KeyboardPCMFile(url: url, sampleRate: rate) else {
            KeyboardCaptureFiles.discard(url)
            return false
        }
        var peak: Float = 0
        var ledger = KeyboardCaptureChunkLedger()
        for offset in stride(from: 0, to: audio.count, by: HandheldProtocol.maxAudioBytes) {
            let block = audio.subdata(in: offset..<min(offset + HandheldProtocol.maxAudioBytes, audio.count))
            let volume = HandheldAudio.samples(block).reduce(Float.zero) { max($0, abs($1)) }
            peak = max(peak, volume)
            _ = ledger.accept(sequence: nil)
            ledger.written(peak: volume, seconds: Double(block.count / 2) / rate)
            file.append(block, checkHeadset: false)
        }
        ledger.stopped(lastSequence: nil, dropped: 0)
        guard file.frames * 2 == audio.count, file.writeErrors == 0 else {
            file.close()
            KeyboardCaptureFiles.discard(url)
            return false
        }
        pcm = file
        chunks = ledger
        capturePeak = peak
        captureEndedEarly = false
        captureSampleRate = rate
        captureDeviceName = "Rabbit R1"
        microphone = KeyboardMicrophoneSetting.choose(headset: nil)
        inputInterrupted = false
        linkStalled = false
        startRoute = nil
        armedAt = nil
        firstAudioAt = nil
        calibration = nil
        checkpointRecord = nil
        isCommitted = true
        isFinishing = false
        isPrivate = false
        self.style = style
        isSearchOrURLField = false
        blocksCapture = false
        fieldTraits = field
        textAround = around
        selectedText = nil
        jobDocument = nil // Recovery may offer Paste, never type into a later keyboard.
        stopped = KeyboardDictationStop(preferences: dictationPreferences)
        handheldReceipt = receipt
        phase = .transcribing
        finishCapture(stop: "rabbit-r1")
        return true
    }
    #endif

    // MARK: - Starting

    /// Opens the microphone ahead of a tap. Returns false where memory is short. `pressedAt`: the
    /// Dictate key's touch-down, where the start's timeline begins.
    @discardableResult
    func arm(pressedAt: ContinuousClock.Instant = .now) -> Bool {
        if phase != .idle { return true }
        guard captureMemory.isAllowed, let hostView else { return false }
        isCommitted = false
        isPrivate = KeyboardPrivateField.isOn
        isFinishing = false
        stopped = nil
        capturePeak = 0
        captureEndedEarly = false
        checkpointRecord = nil
        captureSampleRate = nil
        captureDeviceName = nil
        transcription?.cancel()
        transcription = nil
        calibration = isPrivate ? nil : MicCalibrationSession.current()
        armedAt = pressedAt
        armedWallMs = (Date().timeIntervalSince1970 - pressedAt.duration(to: .now).seconds) * 1_000
        committedAt = nil
        firstPacketAt = nil
        firstAudioAt = nil
        notifiedSilentStopReady = false
        inputInterrupted = false
        linkStalled = false
        startRoute = nil
        startLogged = false
        let capture = self.capture ?? makeCapture(in: hostView)
        pageWasReady = capture.isLoaded
        capture.attach(to: hostView)
        phase = .arming
        #if AFTERWORD_OWNER_BUILD
        armedAudio = Data()
        #endif
        microphone = KeyboardMicrophoneSetting.choose(
            headset: KeyboardMicrophoneSetting.connectedHeadset, calibration: calibration?.mode
        )
        capture.start(microphone)
        microphone.didStart()
        #if AFTERWORD_OWNER_BUILD
        if calibration == nil, !isPrivate {
            let hub = KeyboardTrainingCapture.shared?.store.hubEndpoint()
            if preferences().automaticEngine { HubTranscriptionClient.shared.warmUp(endpoint: hub) }
            // For this dictation's cleanup, if it's back by then; else for the next one's.
            HubContextClient.shared.refresh(endpoint: hub)
        }
        #endif
        return true
    }

    /// The tap: the armed capture becomes a dictation (arming now if the touch-down didn't).
    /// `textAround`: the field's text on each side of the cursor (nil in a field nothing may be kept of).
    /// `selectedText`: non-empty selection when Voice Edit Mode is enabled on a non-literal field.
    @discardableResult
    func begin(
        style: DictationStyle, isSearchOrURLField: Bool = false, blocksCapture: Bool = true, fieldTraits: String? = nil,
        textAround: (before: String?, after: String?) = (nil, nil),
        selectedText: String? = nil
    ) -> Bool {
        if phase == .idle, !arm() { return false }
        guard phase == .arming else { return phase == .starting || phase == .recording }
        isPrivate = isPrivate || KeyboardPrivateField.isOn
        let blocksCapture = blocksCapture || isPrivate
        self.style = style
        self.isSearchOrURLField = isSearchOrURLField
        self.blocksCapture = blocksCapture
        self.fieldTraits = fieldTraits
        self.textAround = blocksCapture ? (nil, nil) : textAround
        self.selectedText = (blocksCapture || isSearchOrURLField) ? nil : selectedText
        isCommitted = true
        committedAt = .now
        #if AFTERWORD_OWNER_BUILD
        KeyboardTrainingHooks.onSkipChange = { [weak self] in self?.checkpoint() }
        #endif
        logStartTimeline()
        phase = pcm == nil ? .starting : .recording
        checkpoint()
        let limit = DispatchWorkItem { [weak self] in self?.stop() }
        durationLimit = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxDuration, execute: limit)
        startLivePreviewIfWanted()
        let prefs = dictationPreferences()
        #if AFTERWORD_OWNER_BUILD
        startHubStream(prefs)
        #endif
        if !isSearchOrURLField, style != .verbatim {
            switch prefs.effectiveHostCleanupTier {
            case .foundationModels: KeyboardFoundationCleanup.prewarm(style: style, preferences: prefs)
            case .automatic where !prefs.hostUsesCloudInAutomatic: break
            case .automatic, .anthropicCloud:
                KeyboardCloudCleanup.openConnection(for: prefs.hostCloudModel, isAutomatic: prefs.effectiveHostCleanupTier == .automatic)
            case .rulesOnly, .localTagger, .localLLM: break
            }
        }
        return true
    }

    func updateStyle(_ style: DictationStyle) {
        self.style = style
    }

    #if AFTERWORD_OWNER_BUILD
    /// Starts sending the dictation to the hub, what was heard before the tap first. Never for Verbatim: the hub's
    /// model always cleans up as it transcribes. The field rule is cleanup's, as in the warm session.
    private func startHubStream(_ preferences: KeyboardPreferences) {
        defer { armedAudio = Data() }
        guard preferences.automaticEngine, style != .verbatim, !isSearchOrURLField, calibration == nil, isKeyboardShown(),
              let endpoint = KeyboardTrainingCapture.shared?.store.hubEndpoint() else { return }
        let stream = HubStreamingSession(endpoint: endpoint)
        if let pcm, !armedAudio.isEmpty { stream.appendInt16(armedAudio, sampleRate: pcm.sampleRate) }
        hubStream = stream
    }

    private func abortHubStream() {
        hubStream?.abort()
        hubStream = nil
        armedAudio = Data()
    }
    #endif

    // MARK: - Ending

    /// The touch-down didn't become a dictation (a slide to the style menu, or another route).
    func discard() {
        guard phase == .arming, !isCommitted else { return }
        abandonCapture()
    }

    /// Stop: transcribe what was said, once the page hands over its last buffer and every chunk
    /// it still holds. `flushDeadline`: transcribe what arrived by then, without waiting on.
    func stop(flushDeadline: TimeInterval? = nil) {
        guard isCommitted, phase == .starting || phase == .recording else { return }
        durationLimit?.cancel()
        durationLimit = nil
        stopped = KeyboardDictationStop(preferences: dictationPreferences)
        phase = .transcribing
        // Never waited for: its recognizer goes now, so the dictation's engine has the room.
        freezeLivePreview()
        capture?.stop()
        // A page that never answers (its process ended) still finishes.
        retainedThroughFlush = self
        retainedBridge = heldDictationBridge()
        scheduleStopFallback(after: flushDeadline ?? Self.flushWait, waitsForArrivals: flushDeadline == nil)
    }

    /// Strong on purpose: the fallback (or the page's "stopped") must run even if the
    /// controller is gone; `finishCapture` and cleanup break the cycle.
    private func scheduleStopFallback(after delay: TimeInterval, waitsForArrivals: Bool) {
        stopFallback?.cancel()
        let fallback = DispatchWorkItem {
            // The page is still sending what it held (at the keyboard's pace): wait on for it.
            if waitsForArrivals, let stopped = self.lastStoppedAt, let last = self.lastChunkAt,
               last.duration(to: .now).seconds < 0.4, stopped.duration(to: .now).seconds < Self.maxFlushWait {
                self.scheduleStopFallback(after: 0.25, waitsForArrivals: true)
                return
            }
            self.finishCapture(stop: waitsForArrivals ? "fallback" : "hide")
        }
        stopFallback = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: fallback)
    }

    /// Cancel: nothing is transcribed and the audio is deleted.
    func cancel() {
        transcription?.cancel()
        transcription = nil
        abandonCapture()
    }

    /// The keyboard is hiding: an armed press is dropped, a dictation under way finishes
    /// without it (the controller holds the result for the next keyboard). Its record gets its
    /// length at once, and its WAV is closed within `hideFlushDeadline`: iOS may end the keyboard
    /// any moment now (a screen lock, an app switch).
    func keyboardWillHide() {
        #if AFTERWORD_OWNER_BUILD
        abortHubStream()
        #endif
        if !isCommitted {
            discard()
        } else if phase == .starting || phase == .recording {
            checkpoint(hiding: true)
            stop(flushDeadline: Self.hideFlushDeadline)
        } else if phase == .transcribing {
            // Abort any in-flight cloud/on-device cleanup wait immediately so the already-transcribed
            // text settles into `KeyboardHeldDictation` before iOS suspends the disappearing extension.
            DictationCleanupDeadlineGate.abortActiveForHide()
            #if AFTERWORD_OWNER_BUILD
            HubTranscriptionClient.shared.abortActiveRequests()
            #endif
            // Hidden right after Stop, while the page still flushes. Stop's own wait goes on (for
            // the last buffer and every chunk still queued, up to `maxFlushWait`): cut short, the
            // end of what was said would be lost, and if iOS ends the keyboard first, the next one
            // mends and transcribes the WAV.
            if !isFinishing { checkpoint(hiding: true) }
        }
    }

    /// Saves the dictation's `KeyboardPendingRecording` while its WAV is still being written: if
    /// iOS ends the keyboard, the next one keeps the WAV from its sweep, mends the header the
    /// writer never closed (`KeyboardWAVRepair`), and transcribes it. Once as it starts recording,
    /// and again with the length so far as the keyboard hides.
    private func checkpoint(hiding: Bool = false) {
        guard isCommitted, let pcm else { return }
        var record = KeyboardPendingRecording(
            id: checkpointRecord?.id ?? UUID().uuidString,
            fileName: pcm.url.lastPathComponent, document: jobDocument, style: style,
            blocksCleanup: isSearchOrURLField,
            isEdit: selectedText?.contains(where: { !$0.isWhitespace }) == true,
            isPrivate: isPrivate,
            seconds: pcm.duration
        )
        noteTraining(in: &record)
        checkpointRecord = record
        KeyboardPendingRecordingStore.begin(record, bridge: heldDictationBridge() ?? retainedBridge)
        guard hiding else { return }
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("dictation:", [
            "checkpoint": "hide",
            "audio": KeyboardDiagnosticsLine.seconds(record.seconds, places: 1),
        ]))
    }

    /// Whether a later keyboard's retry may keep the recording for training (personal builds). Not a
    /// Mic Calibration sentence, whose reference isn't saved with it.
    private func noteTraining(in record: inout KeyboardPendingRecording) {
        #if AFTERWORD_OWNER_BUILD
        record.keepsForTraining = !blocksCapture && calibration == nil && !KeyboardTrainingHooks.skipsCurrentDictation
        #endif
    }

    /// iOS warned about memory: the idle web view (and its content process) goes. A dictation
    /// under way keeps its capture, since dropping it would lose what was said; a live preview
    /// goes back to the waveform.
    func handleMemoryWarning() {
        if livePreview.acceptsAudio || livePreview.phase == .checking { endLivePreview(failing: "memory warning") }
        guard phase == .idle else { return }
        releaseCapture()
    }

    // MARK: - Capture events

    private func makeCapture(in hostView: UIView) -> KeyboardWebCapture {
        let capture = KeyboardWebCapture(host: hostView)
        capture.onEvent = { [weak self] event in self?.handle(event) }
        self.capture = capture
        return capture
    }

    /// Loads the capture page ahead of the first Dictate press, without the microphone (Hex #2089):
    /// no `getUserMedia`, no audio context, no orange dot. Loaded at the press instead, the page
    /// held every keyboard's first dictation back before the microphone could even be asked
    /// (CBT-78). Also how a keyboard holding Lockdown Mode's verdict, which never arms the
    /// microphone, learns that the microphone came back: the page's probe runs as it loads.
    func prepareCapture() {
        guard capture == nil, phase == .idle, captureMemory.isAllowed, let hostView else { return }
        _ = makeCapture(in: hostView)
        refreshBluetoothSession()
    }

    /// While idle, point the extension's inactive session at the connected headset's microphone
    /// (`configureBluetooth`), or drop a stale Bluetooth preference when there's no headset or the
    /// next press goes to the iPhone mic (a Mic Calibration iPhone round, a one-shot dropout
    /// rescue). Never activates the session, and never blocks a press.
    private func refreshBluetoothSession() {
        guard phase == .idle, capture != nil else { return }
        Self.audioSessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            guard let headset = KeyboardMicrophoneSetting.connectedHeadset,
                  !KeyboardMicrophoneSetting.choose(headset: headset, calibration: MicCalibrationSession.current()?.mode).preferIPhone else {
                KeyboardMicrophoneSetting.clearHeadsetPreference(session)
                return
            }
            try? KeyboardMicrophoneSetting.configureBluetooth(session)
        }
    }

    /// Whether WebKit can open the microphone here, as the capture page last found it, kept in the
    /// App Group between keyboards (Hex #3765): Lockdown Mode turns it off.
    static let captureAvailability = KeyboardCaptureAvailability(defaults: KeyboardKitStorage.defaults)

    private func handle(_ event: KeyboardWebCapture.Event) {
        switch event {
        case .capability(let capability):
            guard Self.captureAvailability.record(capability) else { return }
            KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("capture:", [
                "getUserMedia": "\(capability.hasGetUserMedia)",
                "audioContext": "\(capability.hasAudioContext)",
                "result": capability.isUnavailable ? "unavailable" : "available",
            ]))
            onCaptureAvailabilityChange?()
        case .started(let sampleRate, let route):
            guard phase == .arming || phase == .starting || phase == .recording else { return }
            captureDeviceName = route.deviceName
            if startRoute == nil { startRoute = route }
            KeyboardDiagnostics.log.info(AudioRouteDiagnostics(
                surface: "keyboard-webkit",
                deviceName: route.deviceName,
                transport: "webkit",
                hardwareSampleRate: route.hardwareSampleRate,
                tapSampleRate: route.tapSampleRate,
                tapChannels: 1,
                inputLatencyMs: route.latencyMs
            ).logLine)
            if let pinned = route.pinnedDevice, microphone.headset != nil {
                // What the page asked WebKit for, by name.
                KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("mic:", [
                    "prefer": microphone.preference,
                    "pinned": pinned.isEmpty ? "none found" : pinned,
                    "inputs": route.inputs ?? "?",
                ]))
            }
            if pcm == nil {
                do {
                    let url = KeyboardCaptureFiles.makeURL(isPrivate: isPrivate)
                    // Protected from any sweep until it's transcribed or discarded.
                    KeyboardCaptureFiles.protect(url)
                    do {
                        pcm = try KeyboardPCMFile(url: url, sampleRate: sampleRate)
                    } catch {
                        KeyboardCaptureFiles.discard(url)
                        throw error
                    }
                } catch {
                    return fail(.blocked(.captureUnavailable("Couldn't record in the keyboard")))
                }
                chunks = KeyboardCaptureChunkLedger()
            } else {
                inputInterrupted = true
                chunks.restart()
            }
            captureSampleRate = sampleRate
            startLiveSpeechIfReady()
            if isCommitted, phase == .starting {
                phase = .recording
                checkpoint()
            }
        case .samples(let data, let peak, let sequence):
            guard let pcm, phase != .idle else { return }
            lastChunkAt = .now
            // A chunk already written (a repeat) never goes in twice.
            guard chunks.accept(sequence: sequence) else { return }
            chunks.written(peak: peak, seconds: Double(data.count / 2) / max(1, pcm.sampleRate))
            if firstPacketAt == nil { firstPacketAt = lastChunkAt }
            pcm.append(data, checkHeadset: microphone.headset != nil)
            #if AFTERWORD_OWNER_BUILD
            if !isCommitted { armedAudio.append(data) }
            hubStream?.appendInt16(data, sampleRate: pcm.sampleRate)
            #endif
            if firstAudioAt == nil, let first = pcm.dropout.firstSignalFrame, let arrived = lastChunkAt {
                let sinceSignal = Double(pcm.frames - Int64(first)) / pcm.sampleRate
                let heard = arrived - .seconds(sinceSignal)
                firstAudioAt = armedAt.map { max($0, heard) } ?? heard
                logStartTimeline()
                // Already recording: only what the keyboard shows changes (`isHearing`).
                if phase == .recording { onPhaseChange?(phase) }
            } else if firstAudioAt == nil, !notifiedSilentStopReady, canStopBeforeSound {
                notifiedSilentStopReady = true
                onPhaseChange?(phase)
            }
            capturePeak = max(capturePeak, peak)
            onLoudness?(20 * log10(max(peak, 0.000_8)))
            feedLivePreview(data)
        case .stopped(let lastSequence, let dropped, let zeroSeconds, let missingSeconds, let missingAtStopSeconds, let interrupted, let stalled):
            linkStalled = linkStalled || stalled
            inputInterrupted = inputInterrupted || interrupted
            chunks.stopped(
                lastSequence: lastSequence,
                dropped: dropped,
                zeroSeconds: zeroSeconds,
                missingSeconds: missingSeconds,
                missingAtStopSeconds: missingAtStopSeconds
            )
            if phase == .transcribing { finishCapture(stop: "page") }
        case .failed(let message):
            Logger.keyboard.error("in-keyboard capture failed: \(message, privacy: .public)")
            if phase == .transcribing {
                // Failed after Stop, while the page still flushed: what arrived is transcribed,
                // marked incomplete (its last buffer may be gone); its "stopped" never comes.
                if !isFinishing {
                    captureEndedEarly = true
                    finishCapture(stop: "capture failed")
                }
                return
            }
            // A closed context the page couldn't rebuild.
            if endCaptureEarly(stop: "capture failed") { return }
            let line = Self.captureAvailability.isUnavailable
                ? KeyboardCaptureAvailability.lockdownLine
                : "The microphone isn't available in the keyboard"
            fail(.blocked(.captureUnavailable(line)))
        case .processTerminated:
            releaseCapture()
            if phase == .transcribing {
                finishCapture(stop: "process ended")
            } else if !endCaptureEarly(stop: "process ended"), phase != .idle {
                fail(.blocked(.captureUnavailable("The microphone stopped in the keyboard")))
            }
        }
    }

    /// The capture ended by itself mid-dictation: what was already captured is transcribed, marked
    /// incomplete. The page's "stopped" never comes. False when there's nothing to transcribe.
    private func endCaptureEarly(stop: String) -> Bool {
        guard isCommitted, phase == .recording, let pcm, pcm.duration >= Self.minDuration else { return false }
        capture?.stop()
        durationLimit?.cancel()
        durationLimit = nil
        stopped = KeyboardDictationStop(preferences: dictationPreferences)
        phase = .transcribing
        captureEndedEarly = true
        freezeLivePreview()
        finishCapture(stop: stop)
        return true
    }

    /// One line per dictation, once it's both tapped and heard: how long after the press and the
    /// tap the first audio was heard (negative: before the tap), whether the page was already
    /// loaded, and the page's own steps from the press (CBT-78).
    private func logStartTimeline() {
        guard !startLogged, let armedAt, let committedAt, let firstAudioAt else { return }
        startLogged = true
        func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> String {
            "\(from.duration(to: to).milliseconds)ms"
        }
        func page(_ at: Double?) -> String? {
            guard let at, let armedWallMs else { return nil }
            return "\(Int((at - armedWallMs).rounded()))ms"
        }
        let input = AVAudioSession.sharedInstance().currentRoute.inputs.first
        let leading = pcm.flatMap { file in file.dropout.firstSignalFrame.map { Int((Double($0) * 1_000 / file.sampleRate).rounded()) } }
        var fields: [(String, String?)] = [
            ("firstPacket", firstPacketAt.map { ms(armedAt, $0) }),
            ("leadingZeros", leading.map { "\($0)ms" }),
            ("fromPress", ms(armedAt, firstAudioAt)),
            ("fromTap", ms(committedAt, firstAudioAt)),
            ("tapAfterPress", ms(armedAt, committedAt)),
            ("page", pageWasReady ? "ready" : "loading"),
            ("pageStart", page(startRoute?.pageStartAt)),
            ("micOpen", page(startRoute?.microphoneAt)),
            ("contextRunning", page(startRoute?.contextAt)),
            ("device", captureDeviceName ?? "?"),
            ("prefer", microphone.preference),
            ("reason", microphone.reason),
            ("inputPort", input?.portType.rawValue),
            ("matchedID", startRoute?.matched.map(String.init)),
            ("voiceRequested", String(microphone.voiceProcessing)),
            ("echoCancellation", startRoute?.echoCancellation.map(String.init)),
            ("noiseSuppression", startRoute?.noiseSuppression.map(String.init)),
        ]
        if #available(iOS 26.0, *), let bt = input?.bluetoothMicrophoneExtension {
            fields.append(("hqSupported", String(bt.highQualityRecording.isSupported)))
            fields.append(("hqEnabled", String(bt.highQualityRecording.isEnabled)))
        }
        if let calibration { fields.append(("calibration", "round\(calibration.round)")) }
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("start:", fields))
    }

    private func fail(_ outcome: Outcome) {
        let wasCommitted = isCommitted
        abandonCapture()
        // A failed touch-down still tells the controller in-keyboard capture is unavailable,
        // so the tap that follows goes to the warm session; only a dictation reports it.
        if case .blocked(.captureUnavailable) = outcome { onCaptureUnavailable?() }
        if wasCommitted { deliver(outcome) }
    }

    private func deliver(_ outcome: Outcome) {
        // A Mic Calibration dictation that ended before transcription still reports back, so its
        // screen counts it as broken and moves on.
        if let calibration {
            let startDelayMs = armedAt.flatMap { armed in
                firstAudioAt.map { armed.duration(to: $0).milliseconds }
            }
            MicCalibrationResult(clip: calibration.clipID, text: "", startDelayMs: startDelayMs).save()
        }
        _ = onOutcome?(outcome)
    }

    // MARK: - Live preview

    /// A committed dictation: the live preview starts when Apple Speech's model is already
    /// installed here and memory allows (`KeyboardLivePreviewPolicy`); otherwise the waveform alone.
    private func startLivePreviewIfWanted() {
        livePreview.begin()
        livePreviewChunks = 0
        guard #available(iOS 26.0, *) else {
            livePreview.decided(.waveformOnly(reason: "needs iOS 26"))
            return
        }
        livePreviewCheck = Task { [weak self] in
            let installed = await KeyboardSpeechEngine.isInstalledNow()
            guard let self, !Task.isCancelled else { return }
            let decision = KeyboardLivePreviewPolicy.decide(
                appleSpeechInstalled: installed,
                available: Self.memoryHeadroom,
                allowZeroAsUnlimited: Self.allowsZeroHeadroom
            )
            self.livePreview.decided(decision)
            if case .waveformOnly(let reason) = decision {
                KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("preview:", ["result": "waveform", "reason": reason]))
            }
            self.startLiveSpeechIfReady()
        }
    }

    private func startLiveSpeechIfReady() {
        guard #available(iOS 26.0, *), livePreview.acceptsAudio, liveSpeech == nil, let rate = captureSampleRate else { return }
        let speech = KeyboardLiveSpeechPreview(sampleRate: rate)
        speech.onResult = { [weak self] text, isFinal in
            guard let self else { return }
            self.livePreview.receive(text, isFinal: isFinal)
            self.publishLivePreview()
        }
        speech.onFailure = { [weak self] reason in self?.endLivePreview(failing: reason) }
        liveSpeech = speech
        speech.start()
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("preview:", ["result": "on"] + ProcessMemory.current().fields))
    }

    private func feedLivePreview(_ data: Data) {
        guard livePreview.acceptsAudio, #available(iOS 26.0, *), let speech = liveSpeech as? KeyboardLiveSpeechPreview else { return }
        livePreviewChunks += 1
        // About once a second: the preview stops the moment the dictation's room runs low.
        if livePreviewChunks % 24 == 0,
           !KeyboardLivePreviewPolicy.keepsRunning(available: Self.memoryHeadroom, allowZeroAsUnlimited: Self.allowsZeroHeadroom) {
            return endLivePreview(failing: "short of memory")
        }
        speech.append(data)
    }

    /// Done: the words stay as they are while the dictation's engine transcribes; the preview's
    /// recognizer goes now and is never waited for.
    private func freezeLivePreview() {
        livePreviewCheck?.cancel()
        livePreviewCheck = nil
        livePreview.stop()
        cancelLiveSpeech()
        publishLivePreview()
    }

    /// Back to the waveform alone.
    private func endLivePreview(failing reason: String) {
        cancelLiveSpeech()
        guard livePreview.phase != .idle else { return }
        livePreview.fail(reason)
        publishLivePreview()
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("preview:", ["result": "stopped", "reason": reason]))
    }

    private func resetLivePreview() {
        livePreviewCheck?.cancel()
        livePreviewCheck = nil
        cancelLiveSpeech()
        livePreview.reset()
        publishLivePreview()
    }

    private func cancelLiveSpeech() {
        if #available(iOS 26.0, *), let speech = liveSpeech as? KeyboardLiveSpeechPreview {
            speech.cancel()
        }
        liveSpeech = nil
    }

    private func publishLivePreview() {
        onLivePreview?(livePreview.displayText)
    }

    // MARK: - Transcribing

    private func finishCapture(stop: String) {
        stopFallback?.cancel()
        stopFallback = nil
        // The page's "stopped", the fallback, and a process exit can each get here: only
        // the first finishes the dictation.
        guard phase == .transcribing, !isFinishing, let stopped else { return }
        isFinishing = true
        #if AFTERWORD_OWNER_BUILD
        let handheld = handheldReceipt
        handheldReceipt = nil
        #endif
        // The transcription task (or the outcome below) owns the dictation from here.
        defer { retainedThroughFlush = nil }
        // Taken now (falling back to the bridge captured at Stop if the controller already went away).
        let bridge = heldDictationBridge() ?? retainedBridge
        retainedBridge = nil
        let checkpoint = checkpointRecord
        checkpointRecord = nil
        guard let pcm else {
            if let checkpoint { KeyboardPendingRecordingStore.end(checkpoint, bridge: bridge, keep: false) }
            abandonCapture()
            deliver(.nothingHeard)
            return
        }
        self.pcm = nil
        pcm.close()
        let url = pcm.url
        let ledger = chunks
        guard pcm.duration >= Self.minDuration else {
            drop(url, checkpoint: checkpoint, bridge: bridge)
            finishIdle()
            deliver(pcm.writeErrors > 0 ? .failed("Couldn't record in the keyboard") : .nothingHeard)
            return
        }
        guard #available(iOS 26.0, *) else {
            drop(url, checkpoint: checkpoint, bridge: bridge)
            finishIdle()
            deliver(.blocked(.captureUnavailable("Dictating in the keyboard needs iOS 26")))
            return
        }
        let preferences = stopped.preferences
        let document = jobDocument
        let stoppedAt = stopped.at
        let sampleRate = captureSampleRate
        let calibration = self.calibration
        let startDelayMs = armedAt.flatMap { armed in
            firstAudioAt.map { armed.duration(to: $0).milliseconds }
        }
        // Stop to the page's last buffer (the fallback when the page never answers).
        let flush = stoppedAt.duration(to: .now).seconds
        #if AFTERWORD_OWNER_BUILD
        let stopDate = Date().addingTimeInterval(-flush)
        #endif
        // Audio an interruption took (`KeyboardCaptureLossMeter`), a write that failed, or a
        // capture that ended the dictation itself: the capture is incomplete, and the strip says so.
        let capture = KeyboardTranscriptionContext.Capture(
            stop: stop,
            chunks: ledger.received,
            droppedChunks: ledger.droppedChunks,
            complete: ledger.isComplete && pcm.writeErrors == 0 && !linkStalled,
            zeroSeconds: ledger.zeroSeconds,
            missingSeconds: ledger.missingSeconds,
            missingAtStopSeconds: ledger.missingAtStopSeconds,
            writeErrors: pcm.writeErrors,
            interrupted: linkStalled || ledger.lostAudio || pcm.writeErrors > 0 || captureEndedEarly,
            inputInterrupted: inputInterrupted
        )
        var context = KeyboardTranscriptionContext(
            peak: capturePeak,
            typingState: typingModelState(),
            flush: flush,
            capture: capture,
            isSearchOrURLField: isSearchOrURLField,
            blocksCapture: blocksCapture,
            measuresLevels: Self.keepsForTraining(blocksCapture: blocksCapture),
            fieldTraits: fieldTraits,
            isKeyboardShown: isKeyboardShown
        )
        (context.textBefore, context.textAfter) = textAround
        context.selectedText = selectedText
        selectedText = nil
        // The checkpoint's record with its final length, saved before anything else: if no engine
        // can transcribe it now, or iOS ends the keyboard mid-way, the next keyboard does.
        var pending = KeyboardPendingRecording(
            id: checkpoint?.id ?? UUID().uuidString,
            fileName: url.lastPathComponent,
            document: document,
            style: style,
            blocksCleanup: isSearchOrURLField,
            isEdit: context.selectedText?.contains(where: { !$0.isWhitespace }) == true,
            isPrivate: isPrivate,
            seconds: pcm.duration
        )
        noteTraining(in: &pending)
        let record = pending
        KeyboardPendingRecordingStore.begin(record, bridge: bridge)
        if !Self.memoryDecision(for: .transcription).isAllowed {
            // The idle web view's memory goes first: a dictation is worth more than a warm microphone.
            releaseCapture()
        }
        guard Self.memoryDecision(for: .transcription).isAllowed else {
            let isKept = KeyboardPendingRecordingStore.end(record, bridge: bridge, keep: !record.isEdit)
            KeyboardDiagnostics.log.warning(KeyboardDiagnosticsLine.render(
                "dictation:",
                [("engine", "none"), ("result", isKept ? "kept" : "failed"), ("reason", "short of memory"),
                 ("audio", KeyboardDiagnosticsLine.seconds(record.seconds, places: 1))] + ProcessMemory.current().fields
            ))
            Self.recordTelemetry(
                KeyboardLastDictation(
                    engineID: "none", engineLabel: "No engine",
                    selectedEngineLabel: Self.selectedEngineLabel(preferences), fallbackReason: "short of memory",
                    audioSeconds: record.seconds, result: isKept ? .kept : .failed, droppedChunks: ledger.droppedChunks
                ).noting(capture),
                bridge: bridge
            )
            finishIdle()
            deliver(.blocked(.memory))
            #if AFTERWORD_OWNER_BUILD
            handheld?(isKept ? .kept(why: "Saved for retry on iPhone") : .failed(why: "iPhone memory low"))
            #endif
            if !isKept { _ = onOutcome?(Self.notKept) }
            return
        }
        // Analyze a bounded prefix in parallel with recognition. WebKit labels can be
        // wrong, so qualify link failures by sound as well as capture integrity.
        let mic = microphone
        let dropout = pcm.dropout.detected
        let disrupted = inputInterrupted || captureEndedEarly || pcm.writeErrors > 0 ||
            !ledger.stopConfirmed || ledger.droppedChunks > 0 ||
            (ledger.missingSeconds ?? 0) >= KeyboardCaptureLossMeter.lossThreshold ||
            KeyboardMicrophoneSetting.connectedHeadset != mic.headset
        // Measured on every headset clip, disrupted ones too, for the logs and training; `record`
        // ignores a disrupted one, so routing is unchanged.
        let profile = (calibration != nil || mic.headset != nil)
            ? Task.detached(priority: .utility) { MicCalibrationSoundProfile.measure(audioURL: url) }
            : nil
        let phoneSelected = startRoute?.matched == true && mic.preferIPhone
        let trackName = captureDeviceName
        let route = startRoute
        #if AFTERWORD_OWNER_BUILD
        context.hubStream = hubStream
        hubStream = nil
        #endif
        transcription = Task { [weak self] in
            let finished = await Self.transcribe(url, record: record, preferences: preferences, context: context)
            let sound = await profile?.value
            // Cancelled: nothing is transcribed and the audio is deleted.
            guard let finished, !Task.isCancelled else {
                KeyboardPendingRecordingStore.end(record, bridge: bridge, keep: false)
                #if AFTERWORD_OWNER_BUILD
                handheld?(.kept(why: "Cancelled on iPhone"))
                #endif
                return
            }
            let outcome = finished.outcome
            #if AFTERWORD_OWNER_BUILD
            var pipelineDiagnostic = record.isPrivate ? nil : finished.pipelineDiagnostic
            pipelineDiagnostic?.timestamp = stopDate
            #endif
            let observed: String?
            if !disrupted, sound?.isCallLink == true {
                observed = "airpods"
            } else if !disrupted, phoneSelected, sound?.isWideband == true {
                observed = "iphone"
            } else {
                observed = nil
            }
            if let sound {
                mic.record(headsetConfirmed: sound.isCallLink, interrupted: disrupted, dropout: dropout, noisy: sound.noisy)
                let snr = finished.levels.map { $0.activeP90DBFS - $0.noiseFloorDBFS } ?? sound.snrDB
                KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("micSignal:", [
                    "link": sound.isCallLink ? "call-band" : "unconfirmed",
                    "cliffDB": sound.callBandDropDB.map { String(format: "%.1f", $0) } ?? "?",
                    "noisy": String(sound.noisy), "internalGap": String(dropout), "interrupted": String(disrupted),
                    "snrDB": snr.map { String(format: "%.1f", $0) } ?? "?",
                    "micReason": mic.reason,
                    "voiceProcessing": String(mic.voiceProcessing),
                    "echoCancellation": route?.echoCancellation.map(String.init) ?? "?",
                    "noiseSuppression": route?.noiseSuppression.map(String.init) ?? "?",
                ]))
            }
            // Mic Calibration: measured before the WAV moves, reported once the text is in.
            let calibrationResult = calibration.map { session -> MicCalibrationResult in
                let levels = finished.levels ?? DictationAudioLevels.measure(audioURL: url)
                let lowBand = sound?.lowBandDB
                var text = ""
                if case .text(let said, _) = outcome { text = said }
                return MicCalibrationResult(
                    clip: session.clipID, text: text, startDelayMs: startDelayMs, audioSeconds: record.seconds,
                    p90DBFS: levels?.activeP90DBFS, lowBandDB: lowBand,
                    micBySound: dropout ? nil : observed, engine: finished.engineID
                )
            }
            var typed = false
            var finishedAllowsCapture = false
            #if AFTERWORD_OWNER_BUILD
            var settled = record
            // Its tray may have been tapped since Stop.
            let isSkipped = KeyboardTrainingHooks.skipsCurrentDictation
            if isSkipped { settled.keepsForTraining = false }
            var trainingDelivery: KeyboardTrainingDelivery?
            if case .text = outcome, !context.blocksCapture, !isSkipped { trainingDelivery = .held }
            #else
            let settled = record
            #endif
            if let self {
                self.transcription = nil
                self.finishIdle()
                self.finishedFieldAllowsCapture = false
                #if AFTERWORD_OWNER_BUILD
                self.trainingDelivery = trainingDelivery
                #endif
                // The Private section closed meanwhile: its text goes nowhere, and its audio waits for it to open again.
                self.lastCaptureWasInterrupted = capture.interrupted
                self.holdWithoutAutoInsert = false
                if !record.isPrivate || bridge?.mayPass(isPrivate: true, recordedAt: record.recordedAt) == true {
                    typed = self.onOutcome?(outcome) ?? false
                }
                self.lastCaptureWasInterrupted = false
                #if AFTERWORD_OWNER_BUILD
                if typed, var diagnostic = pipelineDiagnostic {
                    diagnostic.stopToInsertMs = stoppedAt.duration(to: .now).milliseconds
                    RecentDictationDiagnostics.record(diagnostic, in: KeyboardKitStorage.defaults)
                }
                #endif
                finishedAllowsCapture = self.finishedFieldAllowsCapture
                self.finishedFieldAllowsCapture = false
                if case .edit = outcome, typed, let notice = finished.cleanupNotice(defaults: KeyboardKitStorage.defaults) {
                    self.onFallback?(notice)
                }
                if case .text = outcome {
                    if let notice = Self.fallbackNotice(finished) {
                        self.onFallback?(capture.interrupted
                            ? KeyboardFallbackNotice(title: "Audio interrupted · \(finished.engineLabel)", detail: notice.detail)
                            : notice)
                    } else if capture.interrupted {
                        self.onFallback?(Self.interruptionNotice)
                    } else if observed == "iphone", mic.reason == "repeated-dropout" {
                        self.onFallback?(KeyboardFallbackNotice(
                            title: "Used iPhone mic this time",
                            detail: "Headset audio cut out twice. Retrying the headset next time."
                        ))
                    } else if let notice = finished.cleanupNotice(defaults: KeyboardKitStorage.defaults) {
                        self.onFallback?(notice)
                    }
                }
                #if AFTERWORD_OWNER_BUILD
                trainingDelivery = self.trainingDelivery
                self.trainingDelivery = nil
                #endif
            }
            // The text is made safe (typed, or held and read back) before the WAV goes; the
            // bridge is this task's own, so a controller gone meanwhile loses nothing.
            let delivery: KeyboardPendingRecordingStore.Delivery
            let heldDocument = self?.holdWithoutAutoInsert == true ? nil : document
            self?.holdWithoutAutoInsert = false
            switch outcome {
            case .text(let text, let style):
                var held = KeyboardHeldDictation(text: text, document: heldDocument, style: style)
                if record.isPrivate { (held.isPrivate, held.recordedAt) = (true, record.recordedAt) }
                #if AFTERWORD_OWNER_BUILD
                var measured = held
                measured.recentDictationDiagnostic = pipelineDiagnostic
                delivery = typed ? .typed : .hold(measured)
                #else
                delivery = typed ? .typed : .hold(held)
                #endif
            case .edit:
                delivery = typed ? .typed : .none(keep: false)
            default:
                delivery = .none(keep: finished.keep)
            }
            let settlement: KeyboardPendingRecordingStore.Settlement
            var retainedWAV: String?
            // The privacy check at its start and again as it finished (`KeyboardCapturePolicy`).
            let keepsNothing = context.blocksCapture || !finishedAllowsCapture
            #if AFTERWORD_OWNER_BUILD
            var keptForTraining: TrainingDictationRecord?
            #endif
            if !keepsNothing, calibration == nil {
                let said: String? = switch outcome {
                case .text(let text, _): text
                case .edit(let replacement, _, _) where typed: replacement
                default: nil
                }
                if let said {
                    Self.remember(said)
                    #if AFTERWORD_OWNER_BUILD
                    Self.tellHub(said, heard: finished.hubDictation)
                    #endif
                }
            }
            settlement = KeyboardPendingRecordingStore.settle(
                settled,
                delivery: delivery,
                bridge: bridge,
                discard: { wavURL in
                    #if AFTERWORD_OWNER_BUILD
                    // Training first: the WAV is moved into its day folder, never copied. A hold that
                    // isn't on disk was lost, not held.
                    var isDelivered = typed
                    if case .hold(let held) = delivery { isDelivered = bridge?.heldDictation?.id == held.id }
                    if isDelivered, let trainingDelivery, let training = KeyboardTrainingCapture.shared {
                        var keptRecord = Self.trainingRecord(
                            record: record, finished: finished, context: context, ledger: ledger,
                            sampleRate: sampleRate, delivery: trainingDelivery,
                            sound: sound, microphone: mic, route: route
                        )
                        if handheld != nil { keptRecord.micReason = "rabbit-r1" }
                        keptRecord.calibration = calibration?.trainingTag(calibrationResult)
                        let kept = training.keepDictation(keptRecord, audio: wavURL)
                        if trainingDelivery.followsOutcome { keptForTraining = kept }
                        if kept?.audioFile != nil { return }
                    }
                    #endif
                    retainedWAV = KeyboardDiagnosticCapture.shared.retainCompletedWAV(
                        from: wavURL,
                        id: record.id,
                        isLiteralOrSensitiveField: keepsNothing
                    )
                }
            )
            #if AFTERWORD_OWNER_BUILD
            if let keptForTraining { self?.onTrainingKept?(keptForTraining) }
            #endif
            calibrationResult?.save()
            if KeyboardDiagnosticCapture.shared.isActive, !keepsNothing {
                let deliveryName: String = switch settlement {
                case .typed: "typed"
                case .held: "held"
                case .holdFailed: "hold_failed"
                case .kept: "kept"
                case .discarded: "discarded"
                }
                KeyboardDiagnosticCapture.shared.recordDictation(
                    DictationDiagnosticRecord(
                        id: record.id,
                        source: "ios-keyboard",
                        selectedEngine: finished.selectedLabel ?? Self.selectedEngineLabel(preferences),
                        actualEngine: finished.engineID,
                        fallbackReason: finished.fallback,
                        promptMode: finished.promptMode,
                        style: record.style.rawValue,
                        audioSeconds: record.seconds,
                        levels: finished.levels,
                        chunks: ledger.received,
                        droppedChunks: ledger.droppedChunks,
                        rawText: finished.rawText,
                        formattedText: finished.formattedText,
                        cleanedText: finished.cleanedText,
                        cleanupTier: finished.cleanupTier,
                        cleanupEngine: finished.cleanupEngine,
                        cleanupStatus: finished.cleanupStatus,
                        cleanupMs: finished.cleanupMs,
                        cleanupReason: finished.cleanupReason,
                        cleanupHTTPStatus: finished.cleanupHTTPStatus,
                        cleanupProvider: finished.cleanupProvider,
                        delivery: deliveryName,
                        typingModelState: context.typingState,
                        totalMs: finished.totalMs,
                        wavFile: retainedWAV
                    )
                )
            }
            #if AFTERWORD_OWNER_BUILD
            if let handheld {
                switch settlement {
                case .typed: handheld(.cursorInserted(app: "iPhone"))
                case .held: handheld(.kept(why: "Tap Paste on iPhone"))
                case .kept, .holdFailed: handheld(.kept(why: "Saved for retry on iPhone"))
                case .discarded:
                    handheld(outcome == .nothingHeard ? .empty : .failed(why: "iPhone did not save audio"))
                }
            }
            #endif
            let expectedPersistence: Bool
            if case .text = outcome {
                expectedPersistence = true
            } else {
                expectedPersistence = finished.keep
            }
            if settlement == .holdFailed {
                _ = self?.onOutcome?(.failed("Couldn't keep the dictation. Kept to try again"))
            } else if settlement == .discarded, expectedPersistence {
                _ = self?.onOutcome?(Self.notKept)
            }
            Self.recordTelemetry(
                finished.telemetry(
                    settlement: settlement,
                    stopToField: typed ? stoppedAt.duration(to: .now) : nil,
                    audioSeconds: record.seconds,
                    droppedChunks: ledger.droppedChunks,
                    retried: false,
                    microphoneName: observed == "airpods" ? mic.headset : (observed == "iphone" ? "iPhone" : trackName)
                ).noting(capture),
                bridge: bridge
            )
        }
    }

    /// Keeps a finished dictation a few minutes as background for the next ones' cleanup, here and in the warm session.
    /// Never one from a field `KeyboardCapturePolicy` refuses.
    static func remember(_ text: String) {
        let bridge = KeyboardKitStorage.bridge
        Task.detached(priority: .utility) {
            if let bridge { RecentDictationContextStore(bridge: bridge).record(text, isSecureTarget: false) }
        }
    }

    #if AFTERWORD_OWNER_BUILD
    /// The same for the owner's Macs. `heard`: what the hub has of it already.
    static func tellHub(_ text: String, heard: HubHeardDictation?) {
        HubContextClient.shared.post(text, heard: heard, endpoint: KeyboardTrainingCapture.shared?.store.hubEndpoint())
    }
    #endif

    /// Its audio went without its text: it couldn't be saved to try again.
    private static let notKept = Outcome.failed("Couldn't keep the dictation. Dictate it again")

    /// Whether this dictation's loudness is measured for Training Capture (personal builds).
    static func keepsForTraining(blocksCapture: Bool) -> Bool {
        #if AFTERWORD_OWNER_BUILD
        return !blocksCapture && (KeyboardTrainingCapture.shared?.isCapturing ?? false)
        #else
        return false
        #endif
    }

    #if AFTERWORD_OWNER_BUILD
    /// The training record for a finished dictation (`docs/TRAINING_CAPTURE.md`). A retried one has no
    /// capture details: another keyboard, or the warm session, recorded it.
    static func trainingRecord(
        record: KeyboardPendingRecording,
        finished: Finished,
        context: KeyboardTranscriptionContext,
        ledger: KeyboardCaptureChunkLedger? = nil,
        sampleRate: Double? = nil,
        delivery: KeyboardTrainingDelivery,
        sound: MicCalibrationSoundProfile.Measurement? = nil,
        microphone: KeyboardMicrophoneSetting.Choice? = nil,
        route: KeyboardWebCapture.RouteInfo? = nil
    ) -> TrainingDictationRecord {
        var kept = TrainingDictationRecord(
            id: record.id, capturedAt: record.recordedAt,
            source: record.place == .appGroup ? .iosWarmSession : .iosKeyboard, rawText: finished.rawText
        )
        kept.selectedEngine = finished.selectedLabel
        kept.actualEngine = finished.engineID
        kept.fallbackReason = finished.fallback
        kept.promptMode = finished.promptMode
        kept.style = record.style.rawValue
        kept.audioSeconds = record.seconds
        kept.sampleRate = sampleRate.map { Int($0.rounded()) }
        kept.chunks = ledger?.received
        kept.droppedChunks = ledger?.droppedChunks
        kept.captureComplete = context.capture?.complete ?? ledger?.isComplete
        kept.zeroSeconds = context.capture.map { KeyboardTranscriptionContext.Capture.rounded($0.zeroSeconds) }
        kept.missingSeconds = context.capture?.missingSeconds.map(KeyboardTranscriptionContext.Capture.rounded)
        kept.missingAtStopSeconds = context.capture?.missingAtStopSeconds.map(KeyboardTranscriptionContext.Capture.rounded)
        kept.levels = finished.levels.map {
            TrainingAudioLevels(peakDBFS: $0.peakDBFS, rmsDBFS: $0.rmsDBFS, activeP90DBFS: $0.activeP90DBFS, noiseFloorDBFS: $0.noiseFloorDBFS)
        }
        kept.formattedText = finished.formattedText
        kept.cleanedText = finished.cleanedText
        kept.cleanupTier = finished.cleanupTier
        kept.cleanupEngine = finished.cleanupEngine
        kept.cleanupStatus = finished.cleanupStatus
        kept.cleanupMs = finished.cleanupMs
        kept.cleanupReason = finished.cleanupReason
        kept.cleanupRejectedText = finished.cleanupRejectedText
        kept.cleanupHTTPStatus = finished.cleanupHTTPStatus
        kept.cleanupProvider = finished.cleanupProvider
        delivery.write(to: &kept)
        kept.fieldTraits = context.fieldTraits
        kept.typingModelState = context.typingState
        kept.totalMs = finished.totalMs
        // Passive microphone telemetry (CBT-103): what the hub's nightly and blind listening read.
        kept.callBandDropDB = sound?.callBandDropDB.map { ($0 * 10).rounded() / 10 }
        kept.micReason = microphone?.reason
        kept.voiceProcessingRequested = microphone?.headset != nil ? microphone?.voiceProcessing : nil
        if route?.echoCancellation != nil || route?.noiseSuppression != nil {
            kept.voiceProcessingApplied = route?.echoCancellation == true || route?.noiseSuppression == true
        }
        kept.appBuild = TrainingDictationRecord.currentAppBuild
        if let confidence = finished.localConfidence {
            kept.localMinLogProb = (confidence.minLogProb * 10_000).rounded() / 10_000
            kept.localMeanLogProb = (confidence.meanLogProb * 10_000).rounded() / 10_000
            kept.localTokenCount = confidence.tokenCount
        }
        kept.localReadyMs = finished.localReadyMs
        kept.hubReadyMs = finished.hubReadyMs
        return kept
    }
    #endif

    /// A capture that isn't transcribed: its WAV goes (with the record a checkpoint saved).
    private func drop(_ url: URL, checkpoint: KeyboardPendingRecording?, bridge: KeyboardBridge?) {
        if let checkpoint {
            KeyboardPendingRecordingStore.end(checkpoint, bridge: bridge, keep: false)
        }
        KeyboardCaptureFiles.discard(url)
    }

    /// A transcription's outcome, whether its recording is kept for another try, and which
    /// engine took it (for Settings' Last dictation; never text).
    struct Finished {
        let outcome: Outcome
        let keep: Bool
        var engineID = "none"
        var engineLabel = "No engine"
        var selectedLabel: String?
        var fallback: String?
        var promptMode: String?
        var rawText = ""
        var formattedText = ""
        var cleanedText = ""
        var levels: DictationAudioLevels?
        var cleanupTier: String?
        var cleanupEngine: String?
        var cleanupStatus: String?
        var cleanupMs: Int?
        var cleanupReason: String?
        #if AFTERWORD_OWNER_BUILD
        var cleanupRejectedText: String?
        #endif
        var cleanupHTTPStatus: Int?
        var cleanupProvider: String?
        /// Why no cloud model cleaned it up, when one was asked for.
        var cloudFailure: CloudFailure?
        var totalMs: Int?
        var localConfidence: CohereNanoConfidence?
        var localReadyMs: Int?
        #if AFTERWORD_OWNER_BUILD
        var hubReadyMs: Int?
        var pipelineDiagnostic: RecentDictationDiagnostic?
        var hubDictation: HubHeardDictation?
        #endif

        /// The strip's notice when the cloud cleanup chosen didn't happen and won't by itself.
        func cleanupNotice(defaults: UserDefaults?) -> KeyboardFallbackNotice? {
            KeyboardCleanupNotice.notice(
                engine: cleanupEngine, status: cleanupStatus, failure: cloudFailure, httpStatus: cleanupHTTPStatus,
                defaults: defaults
            )
        }

        /// Settings' "Last dictation" for it.
        func telemetry(
            settlement: KeyboardPendingRecordingStore.Settlement,
            stopToField: Duration?,
            audioSeconds: Double,
            droppedChunks: Int?,
            retried: Bool,
            microphoneName: String? = nil
        ) -> KeyboardLastDictation {
            let result: KeyboardLastDictation.Result = switch (outcome, settlement) {
            case (.text, .typed), (.edit, .typed): .typed
            case (.text, .held): .held
            case (.text, _): settlement == .discarded ? .failed : .kept
            case (.edit, _): .failed
            case (.nothingHeard, _): .nothingHeard
            case (.blocked, _), (.failed, _): keep && settlement == .kept ? .kept : .failed
            }
            return KeyboardLastDictation(
                engineID: engineID,
                engineLabel: engineLabel,
                selectedEngineLabel: fallback == nil ? nil : selectedLabel,
                fallbackReason: fallback,
                stopToFieldMs: stopToField?.milliseconds,
                audioSeconds: audioSeconds,
                result: result,
                retried: retried ? true : nil,
                droppedChunks: droppedChunks,
                microphoneName: microphoneName,
                cleanupEngine: cleanupEngine,
                cleanupStatus: cleanupStatus,
                cleanupReason: cleanupReason,
                cloudFailure: cloudFailure
            )
        }
    }

    /// Writes Settings' "Last dictation" (`last-dictation.json` beside the bridge; never text).
    static func recordTelemetry(_ entry: KeyboardLastDictation, bridge: KeyboardBridge?) {
        KeyboardLastDictationTelemetry.record(entry, bridge: bridge)
    }

    private static let editFailedMessage = "Rewrite failed, selection unchanged"

    /// The strip's notice for a dictation another engine took: nil when the chosen one did.
    static func fallbackNotice(_ finished: Finished) -> KeyboardFallbackNotice? {
        guard let reason = finished.fallback, finished.engineID != "none" else { return nil }
        let chosen = finished.selectedLabel ?? "The chosen engine"
        let notReady = reason.hasPrefix("set aside") || reason.contains("loading") || reason == "not loaded" || reason.contains("memory")
        return KeyboardFallbackNotice(
            title: "Dictated with \(finished.engineLabel)",
            detail: notReady ? "\(chosen) isn't ready yet" : "\(chosen): \(reason)"
        )
    }

    /// The engine as Settings names it ("Cohere Nano", "Parakeet V2", "Apple Speech", "Cohere 2B (Hub)").
    static func engineLabel(_ engineID: String?) -> String {
        switch engineID {
        case nil, "none"?: "No engine"
        case "apple-speech"?: WarmSessionEngine.appleSpeech.displayName
        case KeyboardCohereNano.engineID?: WarmSessionEngine.cohereNano.displayName
        #if AFTERWORD_OWNER_BUILD
        case HubTranscriptionClient.hubCohere2BEngineID?: "Cohere 2B (Hub)"
        #endif
        case let variant?: ParakeetModelCatalog.shortName(for: variant)
        }
    }

    /// The engine chosen in Settings, as Settings names it.
    static func selectedEngineLabel(_ preferences: KeyboardPreferences) -> String {
        switch preferences.warmEngine {
        case .parakeet: ParakeetModelCatalog.shortName(for: preferences.parakeetVariant)
        case .appleSpeech, .cohereNano: preferences.warmEngine.displayName
        }
    }

    /// How long a dictation with nothing else to take it waits for the chosen model to finish
    /// loading (the first load compiles it: 26 s for Cohere Nano on an iPhone Duo).
    static let loadPatience: Duration = .seconds(60)

    /// What `recognize` did, for the diagnostics line.
    struct Trace {
        let selected: WarmSessionEngine
        /// The engine whose text it is ("none" if none finished).
        var engine: String?
        /// Why the chosen engine didn't take it, when another did.
        var fallback: String?
        var waited: Duration?
        /// "text", "empty" (nothing heard), or "kept" (no engine transcribed it).
        var result = "kept"
        var reason: String?
        var cleanup: String?
        var cleanupEngine: String?
        var cleanupMs: Int?
        var cleanupCold: Bool?
        var cleanupReason: String?
        #if AFTERWORD_OWNER_BUILD
        var cleanupRejectedText: String?
        #endif
        /// The cloud provider asked, and the HTTP status it failed with (even when Automatic then used Fast Local).
        var cleanupHTTPStatus: Int?
        var cleanupProvider: String?
        var cloudFailure: CloudFailure?
        var localConfidence: CohereNanoConfidence?
        var localReadyMs: Int?
        #if AFTERWORD_OWNER_BUILD
        var diagnosticContext = RecentDictationDiagnostic.Context()
        var didFallBackToLocal = false
        var cloudFallbackMs = 0
        var hubStatus: String?
        var hubMs: Int?
        var hubAsrMs: Int?
        var hubReason: String?
        /// What the hub made of its text, when that text won.
        var hubCleanup: HubPipelinedCleanup?
        /// The hub settled the cloud part of this cleanup (`HubPipelinedCleanup.triedCloud`).
        var hubTriedCloud = false
        var hubDictation: HubHeardDictation?
        #endif

        fileprivate mutating func taken(by local: LocalRecognitionResult) {
            engine = local.engine
            fallback = local.fallback
            waited = local.waited
            localConfidence = local.confidence
        }
    }

    /// Transcribes and formats `url` (`record` says its length and style) and logs one
    /// `dictation:` line: the engine, the result, and why another engine took it (never the
    /// text). Nil when cancelled. `retry`: a recording an earlier keyboard left.
    @available(iOS 26.0, *)
    static func transcribe(
        _ url: URL,
        record: KeyboardPendingRecording,
        preferences: KeyboardPreferences,
        context: KeyboardTranscriptionContext,
        retry: Bool = false
    ) async -> Finished? {
        let started = ContinuousClock.now
        var trace = Trace(selected: preferences.warmEngine)
        let shouldCaptureDiagnostics = KeyboardDiagnosticCapture.shared.isActive && !context.blocksCapture
        // Beside the recognition, which it never holds up.
        let levels = shouldCaptureDiagnostics || context.measuresLevels
            ? Task.detached(priority: .utility) { DictationAudioLevels.measure(audioURL: url) } : nil
        let originalSelection = context.selectedText
        let isEditMode = originalSelection?.contains(where: { !$0.isWhitespace }) == true
            && !context.isSearchOrURLField
            && !context.blocksCapture
        let background = Task.detached(priority: .userInitiated) {
            var loaded = KeyboardCleanupBackground.load(
                textBefore: context.textBefore, textAfter: context.textAfter, isPrivate: record.isPrivate,
                bridge: KeyboardKitStorage.bridge
            )
            if isEditMode, let originalSelection {
                loaded.selectedText = originalSelection
            }
            return loaded
        }
        var rawCaptured = ""
        var formattedCaptured = ""
        var cleanedCaptured = ""
        var finished: Finished
        do {
            let raw: String
            do {
                raw = try await recognize(url, audioSeconds: record.seconds, style: record.style, preferences: preferences, context: context, background: background, trace: &trace)
            } catch let failure as LocalRecognitionFailure {
                trace.taken(by: failure.attempt)
                throw failure.error
            }
            rawCaptured = raw
            let cleanupTier = preferences.effectiveHostCleanupTier
            #if AFTERWORD_OWNER_BUILD
            let deviceHasKey = trace.hubCleanup?.isPaused == true
                && ProviderKeyStore.hasKey(for: preferences.hostCloudModel, isAutomatic: cleanupTier == .automatic)
            let hubTriedCloud = !isEditMode && trace.hubCleanup?.triedCloud(deviceHasKey: deviceHasKey) == true
            trace.hubTriedCloud = hubTriedCloud
            let prepared = isEditMode ? nil : trace.hubCleanup?.prepared(for: cleanupTier, deviceHasKey: deviceHasKey)
            // The provider that refused the hub, even when Fast Local then cleans up here: the strip says so.
            if !isEditMode, let hub = trace.hubCleanup {
                trace.cleanupEngine = hub.engine
                trace.cleanupProvider = hub.provider?.rawValue
                trace.cleanupHTTPStatus = hub.httpStatus
                trace.cloudFailure = hubTriedCloud ? hub.failure : nil
            }
            #else
            let hubTriedCloud = false
            let prepared: DictationPipeline.Prepared? = nil
            #endif
            #if AFTERWORD_OWNER_BUILD
            let hubFormatted = (!isEditMode ? trace.hubCleanup?.formattedText : nil).flatMap { $0.isEmpty ? nil : $0 }
            #else
            let hubFormatted: String? = nil
            #endif
            let formatted: String
            if let prepared {
                formatted = prepared.formattedText
            } else if let hubFormatted {
                // Keep the hub's formatted text (which resolved hub-learned email addresses) when falling back to
                // local cleanup after a hub cleanup timeout in Automatic mode.
                formatted = hubFormatted
            } else {
                // Formatting is pure string work: off the main actor, so typing never stalls.
                formatted = await Task.detached(priority: .userInitiated) {
                    DictationFormatter.format(
                        raw,
                        style: record.style,
                        vocabulary: preferences.vocabulary,
                        options: preferences.formatting,
                        isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
                    )
                }.value
            }
            formattedCaptured = formatted
            var finalText = formatted
            var editRewriteSucceeded = false
            let wantsInKeyboardCleanup = isEditMode || cleanupTier == .automatic || cleanupTier == .foundationModels
                || cleanupTier == .anthropicCloud || cleanupTier == .localTagger
            if let cleaned = prepared?.cleaned {
                finalText = cleaned.text
                trace.cleanup = cleaned.outcome.rawValue
                trace.cleanupMs = cleaned.milliseconds
                trace.cleanupReason = cleaned.reason
                #if AFTERWORD_OWNER_BUILD
                trace.cleanupRejectedText = cleaned.rejectedText
                #endif
            } else if !formatted.isEmpty, wantsInKeyboardCleanup {
                let shownNow = await MainActor.run { context.isKeyboardShown() }
                if retry {
                    trace.cleanup = "skipped"
                    trace.cleanupReason = "retry"
                } else if !shownNow {
                    // Keyboard already hid: persist held text immediately instead of risking suspension.
                    trace.cleanup = "skipped"
                    trace.cleanupReason = "hidden"
                } else {
                    let background = await background.value
                    let cleanup = DictationCleanup(
                        background.request(text: formatted, style: record.style, vocabulary: preferences.vocabulary),
                        options: preferences.formatting,
                        projectSymbols: background.projectSymbols,
                        isSearchOrURLField: context.isSearchOrURLField,
                        isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
                    )
                    var cloudAttempt: KeyboardCloudCleanup.Attempt?
                    if !hubTriedCloud,
                       (cleanupTier == .automatic && preferences.hostUsesCloudInAutomatic) || cleanupTier == .anthropicCloud {
                        cloudAttempt = await KeyboardCloudCleanup.run(
                            cleanup, model: preferences.hostCloudModel, isAutomatic: cleanupTier == .automatic,
                            sendsContext: preferences.hostSendsSurroundingContext
                        )
                        trace.cleanupProvider = cloudAttempt?.provider?.rawValue
                        trace.cleanupHTTPStatus = cloudAttempt?.httpStatus
                        trace.cloudFailure = cloudAttempt?.failure
                        #if AFTERWORD_OWNER_BUILD
                        trace.cloudFallbackMs = cloudAttempt?.priorCleanupMs ?? 0
                        #endif
                    }
                    let cleaned: DictationCleanupResult
                    if cleanupTier == .foundationModels {
                        cleaned = await KeyboardFoundationCleanup.run(
                            cleanup, sendsContext: preferences.hostSendsSurroundingContext
                        )
                        trace.cleanupEngine = "apple-fm"
                    } else if let cloud = cloudAttempt?.result {
                        cleaned = cloud
                        trace.cleanupEngine = cloudAttempt?.model?.rawValue ?? preferences.hostCloudModel.rawValue
                    } else if isEditMode {
                        // Fast Local tagger cannot rewrite Edit Mode instructions; fall back to on-device Apple FM.
                        cleaned = await KeyboardFoundationCleanup.run(
                            cleanup, sendsContext: preferences.hostSendsSurroundingContext
                        )
                        trace.cleanupEngine = "apple-fm"
                        #if AFTERWORD_OWNER_BUILD
                        trace.didFallBackToLocal = cloudAttempt != nil
                        #endif
                    } else {
                        cleaned = await KeyboardTaggerCleanup.run(cleanup, typingState: context.typingState)
                        trace.cleanupEngine = "fast-local"
                        #if AFTERWORD_OWNER_BUILD
                        trace.didFallBackToLocal = hubTriedCloud || cloudAttempt != nil
                        #endif
                    }
                    #if AFTERWORD_OWNER_BUILD
                    if cleaned.outcome != .skipped, trace.cleanupEngine != "fast-local" || trace.didFallBackToLocal {
                        trace.diagnosticContext = .init(
                            cleanup.request, includesSurroundingContext: preferences.hostSendsSurroundingContext
                        )
                        if trace.cleanupEngine == "apple-fm" {
                            trace.diagnosticContext = .init(surrounding: trace.diagnosticContext.surrounding)
                        }
                    }
                    #endif
                    finalText = cleaned.text
                    editRewriteSucceeded = isEditMode && cleaned.outcome == .applied
                    trace.cleanup = cleaned.outcome.rawValue
                    trace.cleanupMs = cleaned.milliseconds
                    trace.cleanupCold = cleaned.wasCold
                    trace.cleanupReason = cleaned.reason
                    #if AFTERWORD_OWNER_BUILD
                    trace.cleanupRejectedText = cleaned.rejectedText
                    #endif
                }
            }
            cleanedCaptured = finalText
            if isEditMode, let originalSelection {
                if editRewriteSucceeded {
                    let replacement = DictationEditMode.preserveWhitespace(
                        rewritten: finalText,
                        matching: originalSelection,
                        flattenNewlines: false
                    )
                    if !replacement.isEmpty {
                        cleanedCaptured = replacement
                        trace.result = "edit"
                        finished = Finished(outcome: .edit(replacement, replacing: originalSelection, style: record.style), keep: false)
                    } else {
                        trace.result = "edit_failed"
                        finished = Finished(outcome: .failed(Self.editFailedMessage), keep: false)
                    }
                } else if formatted.isEmpty {
                    trace.result = "empty"
                    finished = Finished(outcome: .nothingHeard, keep: false)
                } else {
                    trace.result = "edit_failed"
                    finished = Finished(
                        outcome: .failed(KeyboardCleanupNotice.editFailed(trace.cloudFailure) ?? Self.editFailedMessage), keep: false
                    )
                }
            } else {
                trace.result = finalText.isEmpty ? "empty" : "text"
                finished = Finished(outcome: finalText.isEmpty ? .nothingHeard : .text(finalText, style: record.style), keep: false)
            }
        } catch is CancellationError {
            return nil
        } catch KeyboardSpeechEngine.Failure.empty {
            trace.result = "empty"
            finished = Finished(outcome: .nothingHeard, keep: false)
        } catch KeyboardSpeechEngine.Failure.needsApp {
            trace.reason = "apple speech model not installed"
            finished = Finished(outcome: .blocked(.speechModel), keep: !isEditMode)
        } catch KeyboardSpeechEngine.Failure.unavailable {
            trace.reason = "apple speech unavailable"
            finished = Finished(outcome: .blocked(.captureUnavailable("Apple Speech isn't available in the keyboard")), keep: !isEditMode)
        } catch {
            trace.reason = "failed"
            finished = Finished(
                outcome: .failed(isEditMode ? "Couldn't transcribe" : "Couldn't transcribe yet. Kept to try again"),
                keep: !isEditMode
            )
        }
        finished.engineID = trace.engine ?? "none"
        finished.engineLabel = engineLabel(trace.engine)
        finished.selectedLabel = selectedEngineLabel(preferences)
        finished.fallback = trace.fallback ?? (trace.engine == nil ? trace.reason : nil)
        finished.promptMode = trace.engine == KeyboardCohereNano.engineID ? (record.style == .verbatim ? "verbatim" : "clean") : nil
        finished.rawText = rawCaptured
        finished.formattedText = formattedCaptured
        finished.cleanedText = cleanedCaptured
        finished.levels = await levels?.value
        finished.cleanupTier = preferences.effectiveHostCleanupTier.rawValue
        finished.cleanupEngine = trace.cleanupEngine
        finished.cleanupStatus = trace.cleanup
        finished.cleanupMs = trace.cleanupMs
        finished.cleanupReason = trace.cleanupReason
        #if AFTERWORD_OWNER_BUILD
        finished.cleanupRejectedText = trace.cleanupRejectedText
        #endif
        finished.cleanupHTTPStatus = trace.cleanupHTTPStatus
        finished.cleanupProvider = trace.cleanupProvider
        finished.cloudFailure = trace.cloudFailure
        finished.localConfidence = trace.localConfidence
        finished.localReadyMs = trace.localReadyMs
        #if AFTERWORD_OWNER_BUILD
        finished.hubReadyMs = trace.hubMs
        finished.hubDictation = trace.hubDictation
        let wentIn = switch finished.outcome {
        case .text, .edit: true
        default: false
        }
        if wentIn, let winner = RecentDictationDiagnostic.Winner(engine: finished.engineID, streamed: trace.hubAsrMs != nil) {
            let provider = trace.cleanupEngine == "fast-local" ? "local"
                : trace.cleanupEngine == "apple-fm" ? "apple"
                : trace.cleanupEngine.flatMap(CloudTextModel.init(rawValue:))?.provider.rawValue ?? trace.cleanupProvider
            let hubContext = trace.hubTriedCloud || trace.hubCleanup?.finalText != nil ? trace.hubCleanup?.context : nil
            finished.pipelineDiagnostic = .init(
                winner: winner,
                audioSeconds: record.seconds,
                stopTailBytes: context.hubStream?.stopTailBytes,
                asrMs: trace.hubAsrMs ?? trace.localReadyMs ?? 0,
                cleanup: .init(
                    provider: provider,
                    model: trace.cleanupEngine,
                    outcome: trace.cleanup.flatMap(DictationCleanupOutcome.init(rawValue:)),
                    reason: trace.cleanupReason,
                    httpStatus: trace.cleanupHTTPStatus,
                    milliseconds: (trace.cleanupMs ?? 0) + trace.cloudFallbackMs
                        + (trace.didFallBackToLocal ? trace.hubCleanup?.ms ?? 0 : 0),
                    localFallback: trace.didFallBackToLocal,
                    cloudFailure: trace.cloudFailure
                ),
                context: hubContext ?? trace.diagnosticContext
            )
        }
        #endif
        finished.totalMs = started.duration(to: .now).milliseconds
        var fields: [(String, String?)] = [
            ("engine", trace.engine ?? "none"),
            ("result", trace.result),
            ("selected", trace.selected.rawValue),
            ("fallback", trace.fallback),
            ("reason", trace.reason),
            ("waited", trace.waited.map { KeyboardDiagnosticsLine.seconds($0.seconds) }),
            ("audio", KeyboardDiagnosticsLine.seconds(record.seconds, places: 1)),
            ("peakDBFS", retry ? nil : context.peakDBFS),
            ("flush", context.flush.map { KeyboardDiagnosticsLine.seconds($0) }),
            ("total", KeyboardDiagnosticsLine.seconds(started.duration(to: .now).seconds)),
            ("typing", context.typingState),
            ("typingReady", context.typingState == "loaded" ? "true" : "false"),
            ("pending", retry ? "retry" : nil),
            ("attempt", retry ? String(record.attempts) : nil),
            ("cleanup", trace.cleanup),
            ("cleanupEngine", trace.cleanupEngine),
            ("cleanupMs", trace.cleanupMs.map(String.init)),
            ("cleanupCold", trace.cleanupCold.map { $0 ? "true" : "false" }),
            ("cleanupReason", trace.cleanupReason),
            ("cleanupHTTPStatus", trace.cleanupHTTPStatus.map(String.init)),
            ("cleanupProvider", trace.cleanupProvider),
            ("nanoMinLP", trace.localConfidence.map { String(format: "%.3f", $0.minLogProb) }),
            ("nanoMeanLP", trace.localConfidence.map { String(format: "%.3f", $0.meanLogProb) }),
            ("nanoTokens", trace.localConfidence.map { String($0.tokenCount) }),
            ("localReadyMs", trace.localReadyMs.map(String.init)),
            ("field", retry ? nil : context.fieldTraits),
        ]
        #if AFTERWORD_OWNER_BUILD
        fields += [
            ("hub", trace.hubStatus),
            ("hubMs", trace.hubMs.map(String.init)),
            ("hubAsrMs", trace.hubAsrMs.map(String.init)),
            ("hubReason", trace.hubReason),
        ]
        #endif
        if let capture = context.capture {
            // Whether every chunk the page made reached the WAV: an incomplete capture says so.
            fields += [
                ("stop", capture.stop),
                ("chunks", String(capture.chunks)),
                ("chunksDropped", capture.droppedChunks > 0 ? String(capture.droppedChunks) : nil),
                ("capture", capture.complete ? "complete" : "incomplete"),
                ("zeroSec", capture.zeroSeconds > 0 ? KeyboardDiagnosticsLine.seconds(capture.zeroSeconds) : nil),
                ("missingSec", capture.missingSeconds.flatMap { $0 > 0 ? KeyboardDiagnosticsLine.seconds($0) : nil }),
                ("missingAtStopSec", capture.missingAtStopSeconds.flatMap { $0 > 0 ? KeyboardDiagnosticsLine.seconds($0) : nil }),
                ("interrupted", String(capture.inputInterrupted)),
                ("writeErrors", capture.writeErrors > 0 ? String(capture.writeErrors) : nil),
            ]
        }
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("dictation:", fields + ProcessMemory.current().fields))
        return finished
    }

    /// The dictation's raw text: Parakeet or Cohere Nano in the keyboard when it's the engine and
    /// can take this recording, else Apple Speech. Empty text from the chosen model is silence
    /// (no engine returned empty text for any of the bench's 542 speech clips), never a reason to
    /// ask Apple Speech again. When the chosen model is still loading (or queued behind the typing
    /// model's load) and Apple Speech's model isn't installed, it waits for the load rather than
    /// lose the recording.
    fileprivate struct LocalRecognitionResult: Sendable {
        var text: String
        var engine: String
        var fallback: String?
        var waited: Duration?
        var confidence: CohereNanoConfidence? = nil
    }

    /// Apple Speech took the dictation and failed, or heard nothing: `attempt` (no text) says why
    /// it was asked at all.
    private struct LocalRecognitionFailure: Error {
        let attempt: LocalRecognitionResult
        let error: any Error
    }

    @available(iOS 26.0, *)
    static func recognize(
        _ url: URL,
        audioSeconds: Double,
        style: DictationStyle = .polished,
        preferences: KeyboardPreferences,
        context: KeyboardTranscriptionContext,
        background: Task<KeyboardCleanupBackground, Never>,
        trace: inout Trace
    ) async throws -> String {
        let recognitionStarted = ContinuousClock.now
        #if AFTERWORD_OWNER_BUILD
        if let stream = context.hubStream {
            // A hidden keyboard, Verbatim, or an explicitly chosen engine keeps recognition local.
            if preferences.automaticEngine, style != .verbatim, await MainActor.run(body: { context.isKeyboardShown() }) {
                let localObserved = OSAllocatedUnfairLock<(readyMs: Int, confidence: CohereNanoConfidence?)?>(initialState: nil)
                let deadline = KeyboardCleanupBackground.hubDeadline(audioSeconds: audioSeconds, preferences: preferences)
                let raced = try await HubTranscriptionRacer.race(
                    // A hub that isn't answering isn't waited for.
                    hubDeadline: HubTranscriptionClient.isAnswering(stream.endpoint) ? deadline : .zero,
                    hub: {
                        await stream.finish(metadata: background.value.hubMetadata(
                            style: style, preferences: preferences, isSearchOrURLField: context.isSearchOrURLField, deadline: deadline
                        ))
                    },
                    local: {
                        let result = try await recognizeLocal(url, audioSeconds: audioSeconds, style: style, preferences: preferences)
                        let readyMs = recognitionStarted.duration(to: .now).milliseconds
                        localObserved.withLock { $0 = (readyMs, result.confidence) }
                        try HubTranscriptionRacer.requireSpeech(in: result.text, orThrow: KeyboardSpeechEngine.Failure.empty)
                        return result
                    }
                )
                let observed = localObserved.withLock { $0 }
                switch raced {
                case .hub(let text, _, let asrMs, let totalMs, let cleanup):
                    trace.engine = HubTranscriptionClient.hubCohere2BEngineID
                    trace.fallback = nil
                    trace.hubStatus = "hit"
                    trace.hubMs = totalMs
                    trace.hubAsrMs = asrMs
                    trace.hubCleanup = cleanup
                    trace.hubDictation = HubHeardDictation(id: stream.streamID, raw: text, cleanup: cleanup)
                    trace.localReadyMs = observed?.readyMs
                    trace.localConfidence = observed?.confidence
                    return text
                case .local(let local, let hubAttempt):
                    trace.taken(by: local)
                    trace.localReadyMs = observed?.readyMs
                    trace.hubStatus = hubAttempt.statusLabel
                    trace.hubMs = hubAttempt.totalMs
                    trace.hubReason = hubAttempt.missReason?.rawValue
                    // The hub may have answered too late, and kept its own text.
                    trace.hubDictation = HubHeardDictation(id: stream.streamID)
                    return local.text
                }
            }
            stream.abort()
        }
        #endif
        let local = try await recognizeLocal(url, audioSeconds: audioSeconds, style: style, preferences: preferences)
        trace.taken(by: local)
        trace.localReadyMs = recognitionStarted.duration(to: .now).milliseconds
        return local.text
    }

    @available(iOS 26.0, *)
    private static func recognizeLocal(
        _ url: URL,
        audioSeconds: Double,
        style: DictationStyle = .polished,
        preferences: KeyboardPreferences
    ) async throws -> LocalRecognitionResult {
        var fallback: String?
        var waited: Duration?
        switch preferences.warmEngine {
        case .parakeet:
            let variant = preferences.parakeetVariant
            let parakeet = KeyboardParakeet.shared
            var result = await parakeet.transcribe(url, audioSeconds: audioSeconds, variant: variant)
            if case .failure(let unavailable) = result, unavailable.reason == KeyboardParakeet.Unavailable.stillLoading {
                let appleInstalled = await KeyboardSpeechEngine.isInstalledNow()
                if !appleInstalled {
                    let waitStarted = ContinuousClock.now
                    let ready = try await parakeet.waitForLoad(of: variant, timeout: loadPatience)
                    waited = waitStarted.duration(to: .now)
                    if ready { result = await parakeet.transcribe(url, audioSeconds: audioSeconds, variant: variant) }
                }
            }
            switch result {
            case .success(let transcript):
                return LocalRecognitionResult(text: transcript.text, engine: variant, fallback: nil, waited: waited)
            case .failure(let unavailable):
                fallback = unavailable.reason
            }
        case .cohereNano:
            let nano = KeyboardCohereNano.shared
            let verbatim = style == .verbatim
            var result = await nano.transcribe(url, audioSeconds: audioSeconds, verbatim: verbatim)
            if case .failure(let unavailable) = result, unavailable.reason == KeyboardCohereNano.Unavailable.stillLoading {
                let appleInstalled = await KeyboardSpeechEngine.isInstalledNow()
                if !appleInstalled {
                    let waitStarted = ContinuousClock.now
                    let ready = try await nano.waitForLoad(timeout: loadPatience)
                    waited = waitStarted.duration(to: .now)
                    if ready { result = await nano.transcribe(url, audioSeconds: audioSeconds, verbatim: verbatim) }
                }
            }
            switch result {
            case .success(let transcript):
                return LocalRecognitionResult(
                    text: transcript.text,
                    engine: KeyboardCohereNano.engineID,
                    fallback: nil,
                    waited: waited,
                    confidence: transcript.confidence
                )
            case .failure(let unavailable):
                fallback = unavailable.reason
            }
        case .appleSpeech:
            break
        }
        var result = LocalRecognitionResult(text: "", engine: "apple-speech", fallback: fallback, waited: waited)
        do {
            result.text = try await KeyboardSpeechEngine.transcribe(url, hints: preferences.vocabulary.recognitionHints)
        } catch let error where !(error is CancellationError) {
            throw LocalRecognitionFailure(attempt: result, error: error)
        }
        return result
    }

    private func finishIdle() {
        #if AFTERWORD_OWNER_BUILD
        abortHubStream()
        #endif
        retainedBridge = nil
        isCommitted = false
        isFinishing = false
        resetLivePreview()
        phase = .idle
    }

    // MARK: - Cleanup

    private func abandonCapture() {
        #if AFTERWORD_OWNER_BUILD
        abortHubStream()
        #endif
        stopFallback?.cancel()
        stopFallback = nil
        retainedThroughFlush = nil
        durationLimit?.cancel()
        durationLimit = nil
        if phase == .arming || phase == .starting || phase == .recording {
            capture?.stop()
        }
        if let checkpoint = checkpointRecord {
            KeyboardPendingRecordingStore.end(checkpoint, bridge: heldDictationBridge() ?? retainedBridge, keep: false)
            checkpointRecord = nil
        }
        retainedBridge = nil
        if let pcm {
            pcm.close()
            KeyboardCaptureFiles.discard(pcm.url)
        }
        pcm = nil
        isCommitted = false
        isFinishing = false
        resetLivePreview()
        phase = .idle
    }

    private func releaseCapture() {
        capture?.tearDown()
        capture = nil
    }
}

extension Logger {
    static let keyboard = Logger(subsystem: "Afterword.Keyboard", category: "dictation")
}

extension KeyboardLastDictation {
    /// With what the capture lost, as numbers (never text): Settings says "audio incomplete".
    func noting(_ capture: KeyboardTranscriptionContext.Capture) -> KeyboardLastDictation {
        var entry = self
        if capture.interrupted { entry.captureIncomplete = true }
        if capture.zeroSeconds > 0 { entry.zeroSeconds = KeyboardTranscriptionContext.Capture.rounded(capture.zeroSeconds) }
        if let missing = capture.missingSeconds, missing > 0 {
            entry.missingSeconds = KeyboardTranscriptionContext.Capture.rounded(missing)
        }
        return entry
    }
}

/// What a dictation's diagnostics line says beside its engine: how loud the capture got, the
/// typing model's state as it finished, and whether the capture was complete (never text).
struct KeyboardTranscriptionContext: Sendable {
    /// How the capture ended, from `KeyboardCaptureChunkLedger`.
    struct Capture: Sendable {
        /// "page" (its "stopped"), "fallback", "hide", "process ended", or "capture failed".
        let stop: String
        let chunks: Int
        let droppedChunks: Int
        /// The page confirmed its end, no chunk was lost, no write failed, and an interruption
        /// took less than 100 ms.
        let complete: Bool
        /// Exact zeros inside the capture, and capture time that never arrived (nil: not measured),
        /// in seconds (`KeyboardCaptureLossMeter`).
        var zeroSeconds: Double = 0
        var missingSeconds: Double?
        /// The part of `missingSeconds` still open at Stop (nil: not measured).
        var missingAtStopSeconds: Double?
        /// Chunks the WAV couldn't take.
        var writeErrors = 0
        /// Audio was lost (an interruption of 100 ms or more, a failed write, or a capture that
        /// ended the dictation itself): the strip says so, and Settings' Last dictation.
        var interrupted = false
        /// The page saw the audio interrupted: a track muted or ended, a context that stopped
        /// running, or a capture started over (diagnostics only).
        var inputInterrupted = false

        /// Seconds to the millisecond, as the training record keeps them.
        static func rounded(_ seconds: Double) -> Double { (seconds * 1000).rounded() / 1000 }
    }

    /// The loudest sample in dBFS ("-23"), nil when unknown (a retried recording).
    let peakDBFS: String?
    let typingState: String
    /// Seconds from Stop until the page handed over its last buffer, nil when unknown.
    let flush: Double?
    /// Nil for a retried recording.
    let capture: Capture?
    /// The field leaves dictation as heard (`KeyboardFieldPolicy.blocksTextCleanup`).
    let isSearchOrURLField: Bool
    /// Nothing of it may be kept (`KeyboardCapturePolicy`): true unless its field passed when it
    /// started. A retried recording's own record says so instead (`keepsForTraining`).
    let blocksCapture: Bool
    /// Its loudness is measured (diagnostics or training keep it).
    let measuresLevels: Bool
    /// Non-PII UITextInputTraits summary ("kb=... ret=... content=...") for diagnostics.
    let fieldTraits: String?
    /// Checked right before LLM cleanup so a disappearing keyboard skips XPC and persists text fast.
    let isKeyboardShown: @MainActor @Sendable () -> Bool
    /// The field's text on each side of the cursor as the dictation started, for its cleanup. Nil when `blocksCapture`.
    var textBefore: String?
    var textAfter: String?
    /// Non-empty selection when Voice Edit Mode is active on a non-literal field.
    var selectedText: String?
    #if AFTERWORD_OWNER_BUILD
    /// The hub's copy of the audio, for its Cohere 2B to race this keyboard's engine. Nil: only this keyboard has it.
    var hubStream: HubStreamingSession?
    #endif

    init(
        peak: Float?,
        typingState: String,
        flush: Double? = nil,
        capture: Capture? = nil,
        isSearchOrURLField: Bool = false,
        blocksCapture: Bool = true,
        measuresLevels: Bool = false,
        fieldTraits: String? = nil,
        isKeyboardShown: @escaping @MainActor @Sendable () -> Bool = { true }
    ) {
        peakDBFS = peak.map { String(format: "%.0f", 20 * log10(max($0, 0.000_01))) }
        self.typingState = typingState
        self.flush = flush
        self.capture = capture
        self.isSearchOrURLField = isSearchOrURLField
        self.blocksCapture = blocksCapture
        self.measuresLevels = measuresLevels
        self.fieldTraits = fieldTraits
        self.isKeyboardShown = isKeyboardShown
    }
}

/// Fast Local inside the keyboard: Hex's `CleanupTaggerV3.1` (`CleanupTagger`), on iPhones with
/// 8 GB of memory or more only. Its model (about 36 MB loaded) loads once a dictation has been
/// transcribed (the microphone closed, the speech model already in memory), never
/// beside another Core ML load (Cohere Nano, Parakeet or the typing model), never without
/// `loadHeadroom` free, and never again once two loads in a row ended the keyboard
/// (`KeyboardModelLoadGuard`). A dictation never waits for it: until it's loaded, the formatter's
/// text goes in. A memory warning lets it go.
@MainActor
enum KeyboardTaggerCleanup {
    /// 8 GB iPhones report a little under 8 GB of physical memory.
    static let minimumPhysicalMemory: UInt64 = 7_000_000_000
    /// Free memory a load needs before it starts (the model adds about 36 MB).
    static let loadHeadroom: UInt64 = 96 << 20
    /// Free memory a run needs.
    static let runHeadroom: UInt64 = 32 << 20

    private static var notedLaunch = false

    static var tagger: CleanupTagger { SharedSpeechModels.cleanupTagger }

    static var isEligibleDevice: Bool {
        ProcessInfo.processInfo.physicalMemory >= minimumPhysicalMemory
    }

    /// Why the model can't load now, or nil when it may (or already has).
    static func loadBlocker(typingState: String) -> String? {
        guard isEligibleDevice else { return "device_memory" }
        guard tagger.isInstalled else { return "not_installed" }
        if tagger.isLoaded { return nil }
        if tagger.isLoading { return "loading" }
        if SharedSpeechModels.cleanupTaggerLoadGuard()?.isSetAside == true { return "set_aside" }
        if KeyboardCohereNano.shared.isLoading || KeyboardParakeet.shared.isLoading || typingState == "loading" {
            return "other_model_loading"
        }
        return KeyboardLocalDictation.hasHeadroom(loadHeadroom) ? nil : "low_memory"
    }

    /// Starts loading the model when nothing stands in the way (after a dictation's transcript).
    static func prewarm(typingState: String) {
        let loads = SharedSpeechModels.cleanupTaggerLoadGuard()
        if !notedLaunch {
            notedLaunch = true
            loads?.noteLaunch()
        }
        guard !tagger.isLoaded, loadBlocker(typingState: typingState) == nil else { return }
        loads?.begin()
        let started = ContinuousClock.now
        let didStart = tagger.prepare { loaded in
            let ms = started.duration(to: .now).milliseconds
            Task { @MainActor in
                SharedSpeechModels.cleanupTaggerLoadGuard()?.end(loaded: loaded)
                KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("cleanup model:", [
                    ("result", loaded ? "loaded" : "failed"),
                    ("ms", String(ms)),
                ] + ProcessMemory.current().fields))
            }
        }
        if !didStart { loads?.end(loaded: false) }
    }

    static func handleMemoryWarning() {
        tagger.unload()
    }

    static func run(_ cleanup: DictationCleanup, typingState: String) async -> DictationCleanupResult {
        // The capture is over and the speech model is in memory: the moment to load, for this
        // dictation if it's quick enough, otherwise for the next.
        let blocker = loadBlocker(typingState: typingState)
        if !tagger.isLoaded, blocker == nil { prewarm(typingState: typingState) }
        if let skipped = cleanup.skipped { return skipped }
        guard isEligibleDevice else { return cleanup.keepingText(.unavailable, "device_memory") }
        guard tagger.isInstalled else { return cleanup.keepingText(.unavailable, "not_installed") }
        guard tagger.isLoaded else { return cleanup.keepingText(.skipped, blocker ?? "loading", wasCold: true) }
        guard KeyboardLocalDictation.hasHeadroom(runHeadroom) else { return cleanup.keepingText(.skipped, "low_memory") }
        // Not `cleanup.run`: a hiding keyboard needn't cut a few milliseconds of work short.
        let started = ContinuousClock.now
        let cleaned = await tagger.cleanIfLoaded(
            cleanup.request.text,
            casual: cleanup.request.style == .casual,
            protectedTerms: cleanup.request.vocabulary.recognitionHints
        )
        let milliseconds = started.duration(to: .now).milliseconds
        guard let cleaned else {
            return cleanup.keepingText(.failed, "tagger", milliseconds: milliseconds, wasCold: false)
        }
        var result = cleanup.checked(cleaned, milliseconds: milliseconds)
        result.wasCold = false
        return result
    }
}

/// Apple's on-device model (`AppleFoundationModels`) for the keyboard's cleanup. It runs in Apple's
/// own process, so none of its weights count against the keyboard's 177 MB Jetsam limit; the keyboard
/// checks its free memory, warms the model as the recording starts, and waits 1.5 s at most.
@MainActor
enum KeyboardFoundationCleanup {
    /// Free memory a request to Apple's process needs.
    private static let headroom: UInt64 = 48 * 1024 * 1024
    /// Tight, so a cold or stalled model never holds up a dictation.
    private static let deadline: Duration = .milliseconds(1_500)
    /// Whether the model has answered this keyboard process yet, for the log's cold and warm.
    private static var hasWarmed = false

    static func prewarm(style: DictationStyle, preferences: KeyboardPreferences) {
        guard KeyboardLocalDictation.hasHeadroom(headroom) else { return }
        FoundationModelsCleanupStage.prewarm(
            style: style, vocabulary: preferences.vocabulary, locale: preferences.formatting.language.map(Locale.init(identifier:))
        )
    }

    static func run(_ cleanup: DictationCleanup, sendsContext: Bool) async -> DictationCleanupResult {
        if let skipped = cleanup.skipped { return skipped }
        guard KeyboardLocalDictation.hasHeadroom(headroom) else { return cleanup.keepingText(.skipped, "low_memory") }
        let stage = FoundationModelsCleanupStage(
            includeSurroundingContext: sendsContext,
            locale: cleanup.options.language.map(Locale.init(identifier:))
        )
        let effectiveDeadline = cleanup.request.selectedText != nil ? Duration.milliseconds(4_000) : deadline
        var result = await cleanup.run(stage, deadline: effectiveDeadline)
        if let why = result.error as? AppleFoundationModels.Unavailable {
            return cleanup.keepingText(why == .unsupportedLocale ? .skipped : .unavailable, why.rawValue)
        }
        result.wasCold = !hasWarmed
        // It answered, whether or not the guard took the reply.
        if result.outcome == .applied || (result.outcome == .failed && result.error == nil) { hasWarmed = true }
        return result
    }
}

/// Text-only BYOK cleanup inside the keyboard, with the key from the Keychain group it shares with
/// Afterword. Only Automatic can get nil back: run Fast Local, because the key, the network or the
/// provider isn't there.
enum KeyboardCloudCleanup {
    private static let deadlineMs = 2_000

    /// Opens the active provider's connection as a dictation starts, sending nothing of it, so its text
    /// doesn't wait for the TLS handshake (about 150 ms on the iPhone Duo). During a 7-day backoff in
    /// Automatic mode, warms the next provider instead of the paused one.
    static func openConnection(for model: CloudTextModel, isAutomatic: Bool) {
        Task.detached(priority: .utility) {
            let failures = CloudCleanupFailureStore(defaults: KeyboardKitStorage.defaults)
            let keys = ProviderKeyStore.allKeys()
            guard let target = CloudCleanupFailover.prewarmModel(
                primary: model,
                isAutomatic: isAutomatic,
                failures: failures,
                apiKeys: { keys[$0] ?? [] }
            ) else { return }
            CloudTextClient.openConnection(for: target)
        }
    }

    /// One cloud cleanup: its result (nil: Automatic runs Fast Local instead), the cloud model that ran (which
    /// may be another provider's while the selected one is backed off), the provider asked, any HTTP error status
    /// observed, and why no cloud model cleaned it up.
    struct Attempt {
        var result: DictationCleanupResult?
        var model: CloudTextModel?
        var provider: DictationCloudProvider?
        var httpStatus: Int?
        var failure: CloudFailure?
        #if AFTERWORD_OWNER_BUILD
        var priorCleanupMs = 0
        #endif
    }

    static func run(_ cleanup: DictationCleanup, model: CloudTextModel, isAutomatic: Bool, sendsContext: Bool) async -> Attempt {
        if let skipped = cleanup.skipped { return Attempt(result: skipped, model: model) }
        let failures = CloudCleanupFailureStore(defaults: KeyboardKitStorage.defaults)
        let keys = ProviderKeyStore.allKeys()
        func failure(_ label: String?) -> CloudFailure? {
            CloudCleanupFailover.failure(
                label: label, primary: model, isAutomatic: isAutomatic, failures: failures, apiKeys: { keys[$0] ?? [] }
            )
        }
        if !isAutomatic {
            guard keys[model.provider] != nil else {
                let label = "missing_key_\(model.provider.rawValue)"
                return Attempt(result: cleanup.keepingText(.skipped, label), model: model, failure: failure(label))
            }
            let label = "backed_off_\(model.provider.rawValue)"
            if let paused = failure(label), !paused.refusals.isEmpty {
                return Attempt(
                    result: cleanup.keepingText(.skipped, label), model: model, provider: model.provider, failure: paused
                )
            }
        }
        let outcome = OSAllocatedUnfairLock<(model: CloudTextModel?, provider: DictationCloudProvider?, httpStatus: Int?)>(
            initialState: (nil, nil, nil)
        )
        let effectiveDeadlineMs = cleanup.request.selectedText != nil ? max(deadlineMs, 4_000) : deadlineMs
        let stage = CloudFailoverCleanupStage(
            config: DictationCloudCleanupConfig(model: model, timeoutMs: effectiveDeadlineMs, sendSurroundingContext: sendsContext),
            isAutomatic: isAutomatic,
            extraDeniedBundleIDs: nil,
            apiKeys: { keys[$0] ?? [] },
            failures: failures,
            onModelOutcome: { attempted, result in
                outcome.withLock { state in
                    switch result {
                    case .success:
                        state.model = attempted
                        if state.httpStatus == nil { state.provider = attempted.provider }
                    case .failure(let error):
                        if state.model == nil { state.model = attempted }
                        if let status = CloudTextError.httpStatus(of: error) {
                            state.provider = attempted.provider
                            state.httpStatus = status
                        } else if state.provider == nil {
                            state.provider = attempted.provider
                        }
                    }
                }
            }
        )
        let result = await cleanup.run(stage, deadline: .milliseconds(effectiveDeadlineMs))
        let heard = outcome.withLock { $0 }
        var attempt = Attempt(
            result: result,
            model: heard.model ?? model,
            provider: heard.provider,
            httpStatus: heard.httpStatus ?? result.error.flatMap(CloudTextError.httpStatus(of:))
        )
        attempt.failure = result.outcome == .applied ? nil : failure(result.reason)
        // Fast Local takes 10-20 ms, so a slow network, dead key or exhausted backoff still gets a cleanup.
        let isUnusable = result.outcome == .timedOut || result.error.map(AutomaticCleanupStage.isUnavailable) == true
        guard isAutomatic, isUnusable, !Task.isCancelled else { return attempt }
        // The dictation's own line reports Fast Local, so only this one shows a dead key, backoff or slow network.
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("cloud cleanup:", [
            ("result", "unavailable"),
            ("engine", (heard.model ?? model).rawValue),
            ("reason", result.reason),
            ("ms", String(result.milliseconds)),
        ]))
        attempt.result = nil
        #if AFTERWORD_OWNER_BUILD
        attempt.priorCleanupMs = result.milliseconds
        #endif
        return attempt
    }
}

/// The App's side of `KeyboardPendingRecordingStore`: its diagnostics log, and retries that
/// transcribe with the keyboard's engines.
@MainActor
enum KeyboardPendingRecordings {
    /// Points the store's `pending:` lines at the keyboard's diagnostics log.
    static func installLog() {
        KeyboardPendingRecordingStore.log = { action, record in
            KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("pending:", [
                "action": action,
                "id": String(record.id.prefix(8)),
                "attempts": String(record.attempts),
                "reported": record.reported ? "true" : "false",
                "audio": KeyboardDiagnosticsLine.seconds(record.seconds, places: 1),
                "age": KeyboardDiagnosticsLine.seconds(Date().timeIntervalSince1970 - record.recordedAt, places: 0),
            ]))
        }
    }

    /// The finished transcription a retry settles with, for its Last dictation line.
    @MainActor
    private final class Box {
        var finished: KeyboardLocalDictation.Finished?
        var record: KeyboardPendingRecording?
    }

    /// Transcribes the next recording kept to try again, if any (`again`: one this keyboard
    /// already couldn't transcribe too). Its text is held durably before its WAV goes, whether or
    /// not the controller that asked is still there; `settled` (held weakly by the caller) hears
    /// how it ended. Returns whether a retry started.
    @available(iOS 26.0, *)
    @discardableResult
    static func retry(
        bridge: KeyboardBridge?,
        preferences: KeyboardPreferences,
        typingState: String,
        again: Bool,
        settled: @escaping @MainActor (KeyboardFallbackNotice?) -> Void
    ) -> Bool {
        let box = Box()
        let task = KeyboardPendingRecordingStore.retry(
            bridge: bridge,
            again: again,
            transcribe: { url, record in
                var measuresLevels = false
                #if AFTERWORD_OWNER_BUILD
                measuresLevels = KeyboardLocalDictation.keepsForTraining(blocksCapture: record.keepsForTraining != true)
                #endif
                let context = KeyboardTranscriptionContext(
                    peak: nil, typingState: typingState, isSearchOrURLField: record.blocksCleanup, measuresLevels: measuresLevels
                )
                guard let finished = await KeyboardLocalDictation.transcribe(
                    url, record: record, preferences: record.isPrivate ? preferences.onThisDeviceOnly : preferences,
                    context: context, retry: true
                ) else { return nil }
                box.finished = finished
                box.record = record
                let text: String? = if case .text(let text, _) = finished.outcome { text } else { nil }
                return KeyboardPendingRecordingStore.RetryTranscription(text: text, style: record.style, keep: finished.keep)
            },
            settled: { settlement in
                if let finished = box.finished, let record = box.record {
                    KeyboardLocalDictation.recordTelemetry(
                        finished.telemetry(settlement: settlement, stopToField: nil, audioSeconds: record.seconds, droppedChunks: nil, retried: true),
                        bridge: bridge
                    )
                }
                if settlement == .discarded, box.finished?.outcome != .nothingHeard {
                    settled(KeyboardFallbackNotice(title: "Couldn't keep the dictation", detail: "Dictate it again"))
                } else if let finished = box.finished, case .text = finished.outcome {
                    settled(KeyboardLocalDictation.fallbackNotice(finished))
                } else {
                    settled(nil)
                }
            },
            discard: { url in
                #if AFTERWORD_OWNER_BUILD
                if keepForTraining(url, box: box, bridge: bridge, typingState: typingState) { return }
                #endif
                KeyboardCaptureFiles.discard(url)
            }
        )
        return task != nil
    }

    #if AFTERWORD_OWNER_BUILD
    /// Keeps a retried recording for training once its text is held, if its record allows it. Returns
    /// whether its WAV was moved. Set-apart WAVs are never archived because saving their latest
    /// metadata (including a tray exclusion) failed.
    private static func keepForTraining(_ url: URL, box: Box, bridge: KeyboardBridge?, typingState: String) -> Bool {
        guard !url.lastPathComponent.hasSuffix(".set-apart.wav"),
              let finished = box.finished, let record = box.record, record.keepsForTraining == true,
              case .text(let text, _) = finished.outcome, bridge?.heldDictation?.text == text else { return false }
        let kept = KeyboardLocalDictation.trainingRecord(
            record: record, finished: finished,
            context: KeyboardTranscriptionContext(peak: nil, typingState: typingState), delivery: .retried
        )
        return KeyboardTrainingCapture.shared?.keepDictation(kept, audio: url)?.audioFile != nil
    }
    #endif
}
