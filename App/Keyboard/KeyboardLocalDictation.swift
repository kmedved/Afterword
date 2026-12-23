import AfterwordCore
import AfterwordKeyboardKit
import AVFAudio
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import Security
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
/// A recording is never lost to a model that isn't ready: it's saved as a
/// `KeyboardPendingRecording` as it starts transcribing (or the moment the keyboard hides
/// mid-dictation), a dictation with nothing else to take it waits for the chosen model to finish
/// loading, and one no engine could transcribe (or that iOS ended the keyboard during) is
/// transcribed by the next keyboard (`KeyboardPendingRecordingStore`). Its WAV goes only once its
/// text is typed, or held and read back from the App Group.
/// With Settings › Keyboard › Live preview on, Apple Speech (only when its model is already
/// installed, and with room to spare) shows the words in the recording panel as they're said;
/// the chosen engine still transcribes the whole recording on Done (`KeyboardLivePreview`).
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
    /// As the keyboard hides mid-dictation, its record is saved at once and its WAV closed this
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
    /// A finished dictation's text was held for Paste dictation (the controller reads the bridge).
    var onHeld: (() -> Void)?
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
    /// The microphone couldn't open in the keyboard (permission, or the page failed).
    var onCaptureUnavailable: (() -> Void)?
    /// The page's probe changed the kept Lockdown Mode verdict (`captureAvailability`).
    var onCaptureAvailabilityChange: (() -> Void)?
    /// The style and vocabulary a finished dictation is formatted with, read as it finishes.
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
    private var isSearchOrURLField = false
    /// Nothing of this dictation is kept (diagnostics, training): its field failed
    /// `KeyboardCapturePolicy` when it started.
    private var blocksCapture = true
    /// Set by the controller as this dictation finishes: it's still in the field it started in,
    /// whose traits still pass `KeyboardCapturePolicy`. Otherwise diagnostics and training keep
    /// nothing of it (the field may have become a code or card field while it was spoken).
    var finishedFieldAllowsCapture = false
    private var fieldTraits: String?
    #if AFTERWORD_OWNER_BUILD
    /// Set by the controller as it types this dictation, once its field passes the privacy check
    /// again: what went in, for Training Capture. Nil: not kept.
    var trainingInsertion: String?
    /// A dictation was kept for training: the controller follows what becomes of it.
    var onTrainingKept: ((TrainingDictationRecord) -> Void)?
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
    /// When Stop was tapped for the latest dictation (its Stop-to-field time in the log).
    private(set) var lastStoppedAt: ContinuousClock.Instant?
    /// This capture's numbered chunks: whether every one the page made reached the WAV.
    private var chunks = KeyboardCaptureChunkLedger()
    /// The capture itself ended the dictation mid-recording (it failed, or its process ended):
    /// whatever was said after that is lost.
    private var captureEndedEarly = false
    /// When the latest chunk arrived (Stop waits on while they still do).
    private var lastChunkAt: ContinuousClock.Instant?
    /// The record saved as the keyboard hid mid-dictation (`checkpoint`), reused as it finishes.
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

    /// The WAV being written now, which a sweep must leave alone.
    var activeFileURL: URL? { pcm?.url }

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

    static var memoryHeadroom: UInt64 { UInt64(os_proc_available_memory()) }

    /// The memory guard's decision for starting a capture now: a web view already made needs less.
    var captureMemory: KeyboardMemoryGuard.Decision {
        Self.memoryDecision(for: capture == nil ? .coldCapture : .warmCapture)
    }

    // MARK: - Starting

    /// Opens the microphone ahead of a tap. Returns false where memory is short. `pressedAt`: the
    /// Dictate key's touch-down, where the start's timeline begins.
    @discardableResult
    func arm(pressedAt: ContinuousClock.Instant = .now) -> Bool {
        if phase != .idle { return true }
        guard captureMemory.isAllowed, let hostView else { return false }
        isCommitted = false
        isFinishing = false
        capturePeak = 0
        captureEndedEarly = false
        checkpointRecord = nil
        captureSampleRate = nil
        captureDeviceName = nil
        transcription?.cancel()
        transcription = nil
        calibration = MicCalibrationSession.current()
        armedAt = pressedAt
        armedWallMs = (Date().timeIntervalSince1970 - Self.seconds(pressedAt.duration(to: .now))) * 1_000
        committedAt = nil
        firstPacketAt = nil
        firstAudioAt = nil
        inputInterrupted = false
        linkStalled = false
        startRoute = nil
        startLogged = false
        let capture = self.capture ?? makeCapture(in: hostView)
        pageWasReady = capture.isLoaded
        capture.attach(to: hostView)
        phase = .arming
        microphone = KeyboardMicrophoneSetting.choose(
            headset: KeyboardMicrophoneSetting.connectedHeadset, calibration: calibration?.mode
        )
        capture.start(microphone)
        microphone.didStart()
        #if AFTERWORD_OWNER_BUILD
        if calibration == nil, preferences().automaticEngine {
            HubTranscriptionClient.shared.warmUp(endpoint: KeyboardTrainingCapture.shared?.store.hubEndpoint())
        }
        #endif
        return true
    }

    /// The tap: the armed capture becomes a dictation (arming now if the touch-down didn't).
    @discardableResult
    func begin(style: DictationStyle, isSearchOrURLField: Bool = false, blocksCapture: Bool = true, fieldTraits: String? = nil) -> Bool {
        if phase == .idle, !arm() { return false }
        guard phase == .arming else { return phase == .starting || phase == .recording }
        self.style = style
        self.isSearchOrURLField = isSearchOrURLField
        self.blocksCapture = blocksCapture
        self.fieldTraits = fieldTraits
        isCommitted = true
        committedAt = .now
        logStartTimeline()
        phase = pcm == nil ? .starting : .recording
        let limit = DispatchWorkItem { [weak self] in self?.stop() }
        durationLimit = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxDuration, execute: limit)
        startLivePreviewIfWanted()
        let prefs = preferences()
        if !isSearchOrURLField, style != .verbatim, prefs.hostCleanupTier == .foundationModels {
            KeyboardFoundationCleanup.prewarm(style: style, preferences: prefs)
        }

        return true
    }

    func updateStyle(_ style: DictationStyle) {
        self.style = style
    }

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
        phase = .transcribing
        lastStoppedAt = .now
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
               Self.seconds(last.duration(to: .now)) < 0.4, Self.seconds(stopped.duration(to: .now)) < Self.maxFlushWait {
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
    /// without it (the controller holds the result for the next keyboard). Its record is saved
    /// at once, and its WAV closed within `hideFlushDeadline`, so iOS ending the keyboard (a
    /// screen lock, an app switch) can't lose it to the next keyboard's sweep.
    func keyboardWillHide() {
        if !isCommitted {
            discard()
        } else if phase == .starting || phase == .recording {
            checkpoint()
            stop(flushDeadline: Self.hideFlushDeadline)
        } else if phase == .transcribing {
            // Abort any in-flight cloud/on-device cleanup wait immediately so the already-transcribed
            // text settles into `KeyboardHeldDictation` before iOS suspends the disappearing extension.
            KeyboardFoundationCleanup.DeadlineGate.abortActiveForHide()
            #if AFTERWORD_OWNER_BUILD
            HubTranscriptionClient.shared.abortActiveRequests()
            #endif
            // Hidden right after Stop, while the page still flushes: nothing has saved its record
            // yet (`finishCapture` does, up to `maxFlushWait` later), so it's saved now. Stop's own
            // wait goes on (for the last buffer and every chunk still queued): cut short, the end
            // of what was said would be lost, and if iOS ends the keyboard first, the next one
            // mends and transcribes the WAV.
            if !isFinishing { checkpoint() }
        }
    }

    /// Saves the dictation's `KeyboardPendingRecording` now, before its WAV is finished: if iOS
    /// ends the keyboard first, the next keyboard keeps the WAV from its sweep, mends the header
    /// the writer never closed (`KeyboardWAVRepair`), and transcribes it.
    private func checkpoint() {
        guard let pcm, checkpointRecord == nil else { return }
        let record = KeyboardPendingRecording(
            fileName: pcm.url.lastPathComponent, document: jobDocument, style: style,
            blocksCleanup: isSearchOrURLField, seconds: pcm.duration
        )
        checkpointRecord = record
        KeyboardPendingRecordingStore.begin(record, bridge: heldDictationBridge() ?? retainedBridge)
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("dictation:", [
            "checkpoint": "hide",
            "audio": KeyboardDiagnosticsLine.seconds(record.seconds, places: 1),
        ]))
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
    static let captureAvailability = KeyboardCaptureAvailability(
        defaults: KeyboardBridge.appGroupIdentifier().flatMap { UserDefaults(suiteName: $0) }
    )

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
                    let url = KeyboardCaptureFiles.makeURL()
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
            if isCommitted, phase == .starting { phase = .recording }
        case .samples(let data, let peak, let sequence):
            guard let pcm, phase != .idle else { return }
            lastChunkAt = .now
            // A chunk already written (a repeat) never goes in twice.
            guard chunks.accept(sequence: sequence) else { return }
            chunks.written(peak: peak, seconds: Double(data.count / 2) / max(1, pcm.sampleRate))
            if firstPacketAt == nil { firstPacketAt = lastChunkAt }
            pcm.append(data, checkHeadset: microphone.headset != nil)
            if firstAudioAt == nil, let first = pcm.dropout.firstSignalFrame, let arrived = lastChunkAt {
                let sinceSignal = Double(pcm.frames - Int64(first)) / pcm.sampleRate
                let heard = arrived - .seconds(sinceSignal)
                firstAudioAt = armedAt.map { max($0, heard) } ?? heard
                logStartTimeline()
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
            if isCommitted, phase == .recording, let pcm, pcm.duration >= Self.minDuration {
                // The capture failed mid-dictation (a closed context it couldn't rebuild): what was
                // already captured is transcribed, as when the page's process ends, marked incomplete.
                // Its microphone is released; its "stopped" never comes (the page stopped running).
                capture?.stop()
                durationLimit?.cancel()
                durationLimit = nil
                phase = .transcribing
                lastStoppedAt = .now
                captureEndedEarly = true
                freezeLivePreview()
                finishCapture(stop: "capture failed")
                return
            }
            let line = Self.captureAvailability.isUnavailable
                ? KeyboardCaptureAvailability.lockdownLine
                : "The microphone isn't available in the keyboard"
            fail(.blocked(.captureUnavailable(line)))
        case .processTerminated:
            releaseCapture()
            if phase == .transcribing {
                finishCapture(stop: "process ended")
            } else if isCommitted, phase == .recording, let pcm, pcm.duration >= Self.minDuration {
                // The page's process ended mid-dictation: transcribe what was already captured.
                durationLimit?.cancel()
                durationLimit = nil
                phase = .transcribing
                captureEndedEarly = true
                freezeLivePreview()
                finishCapture(stop: "process ended")
            } else if phase != .idle {
                fail(.blocked(.captureUnavailable("The microphone stopped in the keyboard")))
            }
        }
    }

    /// One line per dictation, once it's both tapped and heard: how long after the press and the
    /// tap the first audio was heard (negative: before the tap), whether the page was already
    /// loaded, and the page's own steps from the press (CBT-78).
    private func logStartTimeline() {
        guard !startLogged, let armedAt, let committedAt, let firstAudioAt else { return }
        startLogged = true
        func ms(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> String {
            "\(Int((Self.seconds(from.duration(to: to)) * 1_000).rounded()))ms"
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
                firstAudioAt.map { Int((Self.seconds(armed.duration(to: $0)) * 1_000).rounded()) }
            }
            MicCalibrationResult(clip: calibration.clipID, text: "", startDelayMs: startDelayMs).save()
        }
        _ = onOutcome?(outcome)
    }

    // MARK: - Live preview

    /// A committed dictation: the live preview starts when it's on, Apple Speech's model is
    /// already installed here, and memory allows (`KeyboardLivePreviewPolicy`); otherwise the
    /// waveform alone, as always.
    private func startLivePreviewIfWanted() {
        livePreview.begin()
        livePreviewChunks = 0
        guard #available(iOS 26.0, *), KeyboardLivePreviewSetting.isEnabled else {
            livePreview.decided(.waveformOnly(reason: "off"))
            return
        }
        livePreviewCheck = Task { [weak self] in
            let installed = await KeyboardSpeechEngine.isInstalledNow()
            guard let self, !Task.isCancelled else { return }
            let decision = KeyboardLivePreviewPolicy.decide(
                enabled: true,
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
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("preview:", ["result": "on"] + KeyboardParakeet.memory().fields))
    }

    private func feedLivePreview(_ data: Data) {
        guard livePreview.acceptsAudio, #available(iOS 26.0, *), let speech = liveSpeech as? KeyboardLiveSpeechPreview else { return }
        livePreviewChunks += 1
        // About once a second: the preview stops the moment the dictation's room runs low.
        if livePreviewChunks % 12 == 0,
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
        guard phase == .transcribing, !isFinishing else { return }
        isFinishing = true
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
        let preferences = preferences()
        let document = jobDocument
        let stoppedAt = lastStoppedAt
        let sampleRate = captureSampleRate
        let calibration = self.calibration
        let startDelayMs = armedAt.flatMap { armed in
            firstAudioAt.map { Int((Self.seconds(armed.duration(to: $0)) * 1_000).rounded()) }
        }
        // Stop to the page's last buffer (the fallback when the page never answers).
        let flush = stoppedAt.map { Self.seconds($0.duration(to: .now)) }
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
        #if AFTERWORD_OWNER_BUILD
        context.hubEndpoint = calibration == nil ? KeyboardTrainingCapture.shared?.store.hubEndpoint() : nil
        #endif
        // Saved before anything else (the checkpoint's record, when the keyboard hid, with its
        // final length): if no engine can transcribe it now, or iOS ends the keyboard mid-way,
        // the next keyboard transcribes it.
        let record = KeyboardPendingRecording(
            id: checkpoint?.id ?? UUID().uuidString,
            fileName: url.lastPathComponent,
            document: document,
            style: style,
            blocksCleanup: isSearchOrURLField,
            seconds: pcm.duration,
            recordedAt: checkpoint?.recordedAt ?? Date().timeIntervalSince1970
        )
        KeyboardPendingRecordingStore.begin(record, bridge: bridge)
        if !Self.memoryDecision(for: .transcription).isAllowed {
            // The idle web view's memory goes first: a dictation is worth more than a warm microphone.
            releaseCapture()
        }
        guard Self.memoryDecision(for: .transcription).isAllowed else {
            KeyboardDiagnostics.log.warning(KeyboardDiagnosticsLine.render(
                "dictation:",
                [("engine", "none"), ("result", "kept"), ("reason", "short of memory"),
                 ("audio", KeyboardDiagnosticsLine.seconds(record.seconds, places: 1))] + KeyboardParakeet.memory().fields
            ))
            KeyboardPendingRecordingStore.end(record, bridge: bridge, keep: true)
            Self.recordTelemetry(
                KeyboardLastDictation(
                    engineID: "none", engineLabel: "No engine",
                    selectedEngineLabel: Self.selectedEngineLabel(preferences), fallbackReason: "short of memory",
                    audioSeconds: record.seconds, result: .kept, droppedChunks: ledger.droppedChunks
                ).noting(capture),
                bridge: bridge
            )
            finishIdle()
            deliver(.blocked(.memory))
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
        transcription = Task { [weak self] in
            let finished = await Self.transcribe(url, record: record, preferences: preferences, context: context)
            let sound = await profile?.value
            // Cancelled: nothing is transcribed and the audio is deleted.
            guard let finished, !Task.isCancelled else {
                KeyboardPendingRecordingStore.end(record, bridge: bridge, keep: false)
                return
            }
            let outcome = finished.outcome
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
            var trainingInsertion: String?
            #endif
            if let self {
                self.transcription = nil
                self.finishIdle()
                self.finishedFieldAllowsCapture = false
                typed = self.onOutcome?(outcome) ?? false
                finishedAllowsCapture = self.finishedFieldAllowsCapture
                self.finishedFieldAllowsCapture = false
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
                    }
                }
                #if AFTERWORD_OWNER_BUILD
                trainingInsertion = self.trainingInsertion
                self.trainingInsertion = nil
                #endif
            }
            // The text is made safe (typed, or held and read back) before the WAV goes; the
            // bridge is this task's own, so a controller gone meanwhile loses nothing.
            let delivery: KeyboardPendingRecordingStore.Delivery
            if case .text(let text, let style) = outcome {
                delivery = typed ? .typed : .hold(KeyboardHeldDictation(text: text, document: document, style: style))
            } else {
                delivery = .none(keep: finished.keep)
            }
            let settlement: KeyboardPendingRecordingStore.Settlement
            var retainedWAV: String?
            // The privacy check at its start and again as it finished (`KeyboardCapturePolicy`).
            let keepsNothing = context.blocksCapture || !finishedAllowsCapture
            #if AFTERWORD_OWNER_BUILD
            var keptForTraining: TrainingDictationRecord?
            #endif
            settlement = KeyboardPendingRecordingStore.settle(
                record,
                delivery: delivery,
                bridge: bridge,
                discard: { wavURL in
                    #if AFTERWORD_OWNER_BUILD
                    // Training first: the WAV is moved into its day folder, never copied.
                    if typed, !keepsNothing, let trainingInsertion, let training = KeyboardTrainingCapture.shared {
                        var keptRecord = Self.trainingRecord(
                            record: record, finished: finished, context: context, ledger: ledger,
                            sampleRate: sampleRate, inserted: trainingInsertion,
                            sound: sound, microphone: mic, route: route
                        )
                        keptRecord.calibration = calibration?.trainingTag(calibrationResult)
                        let kept = training.keepDictation(keptRecord, audio: wavURL)
                        keptForTraining = kept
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
                        delivery: deliveryName,
                        typingModelState: context.typingState,
                        totalMs: finished.totalMs,
                        wavFile: retainedWAV
                    )
                )
            }
            switch settlement {
            case .held:
                self?.onHeld?()
            case .holdFailed:
                _ = self?.onOutcome?(.failed("Couldn't keep the dictation. Kept to try again"))
            case .typed, .kept, .discarded:
                break
            }
            Self.recordTelemetry(
                finished.telemetry(
                    settlement: settlement,
                    stopToField: typed ? stoppedAt.map { $0.duration(to: .now) } : nil,
                    audioSeconds: record.seconds,
                    droppedChunks: ledger.droppedChunks,
                    retried: false,
                    microphoneName: observed == "airpods" ? mic.headset : (observed == "iphone" ? "iPhone" : trackName)
                ).noting(capture),
                bridge: bridge
            )
        }
    }

    /// Whether this dictation's loudness is measured for Training Capture (personal builds).
    private static func keepsForTraining(blocksCapture: Bool) -> Bool {
        #if AFTERWORD_OWNER_BUILD
        return !blocksCapture && (KeyboardTrainingCapture.shared?.isCapturing ?? false)
        #else
        return false
        #endif
    }

    #if AFTERWORD_OWNER_BUILD
    /// The training record for a typed dictation (`docs/TRAINING_CAPTURE.md`).
    private static func trainingRecord(
        record: KeyboardPendingRecording,
        finished: Finished,
        context: KeyboardTranscriptionContext,
        ledger: KeyboardCaptureChunkLedger,
        sampleRate: Double?,
        inserted: String,
        sound: MicCalibrationSoundProfile.Measurement?,
        microphone: KeyboardMicrophoneSetting.Choice,
        route: KeyboardWebCapture.RouteInfo?
    ) -> TrainingDictationRecord {
        var kept = TrainingDictationRecord(id: record.id, capturedAt: record.recordedAt, source: .iosKeyboard, rawText: finished.rawText)
        kept.selectedEngine = finished.selectedLabel
        kept.actualEngine = finished.engineID
        kept.fallbackReason = finished.fallback
        kept.promptMode = finished.promptMode
        kept.style = record.style.rawValue
        kept.audioSeconds = record.seconds
        kept.sampleRate = sampleRate.map { Int($0.rounded()) }
        kept.chunks = ledger.received
        kept.droppedChunks = ledger.droppedChunks
        kept.captureComplete = context.capture?.complete ?? ledger.isComplete
        kept.zeroSeconds = context.capture.map { KeyboardTranscriptionContext.Capture.rounded($0.zeroSeconds) }
        kept.missingSeconds = context.capture?.missingSeconds.map(KeyboardTranscriptionContext.Capture.rounded)
        kept.missingAtStopSeconds = context.capture?.missingAtStopSeconds.map(KeyboardTranscriptionContext.Capture.rounded)
        kept.levels = finished.levels.map {
            TrainingAudioLevels(peakDBFS: $0.peakDBFS, rmsDBFS: $0.rmsDBFS, activeP90DBFS: $0.activeP90DBFS, noiseFloorDBFS: $0.noiseFloorDBFS)
        }
        kept.formattedText = finished.formattedText
        kept.cleanedText = finished.cleanedText
        kept.insertedText = inserted
        kept.cleanupTier = finished.cleanupTier
        kept.cleanupEngine = finished.cleanupEngine
        kept.cleanupStatus = finished.cleanupStatus
        kept.cleanupMs = finished.cleanupMs
        kept.cleanupReason = finished.cleanupReason
        kept.delivery = "typed"
        kept.fieldTraits = context.fieldTraits
        kept.typingModelState = context.typingState
        kept.totalMs = finished.totalMs
        // Passive microphone telemetry (CBT-103): what the hub's nightly and blind listening read.
        kept.callBandDropDB = sound?.callBandDropDB.map { ($0 * 10).rounded() / 10 }
        kept.micReason = microphone.reason
        kept.voiceProcessingRequested = microphone.headset != nil ? microphone.voiceProcessing : nil
        if route?.echoCancellation != nil || route?.noiseSuppression != nil {
            kept.voiceProcessingApplied = route?.echoCancellation == true || route?.noiseSuppression == true
        }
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
        var totalMs: Int?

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
            case (.text, .typed): .typed
            case (.text, .held): .held
            case (.text, _): .kept
            case (.nothingHeard, _): .nothingHeard
            case (.blocked, _), (.failed, _): keep && settlement == .kept ? .kept : .failed
            }
            return KeyboardLastDictation(
                engineID: engineID,
                engineLabel: engineLabel,
                selectedEngineLabel: fallback == nil ? nil : selectedLabel,
                fallbackReason: fallback,
                stopToFieldMs: stopToField.map { Int((KeyboardLocalDictation.seconds($0) * 1000).rounded()) },
                audioSeconds: audioSeconds,
                result: result,
                retried: retried ? true : nil,
                droppedChunks: droppedChunks,
                microphoneName: microphoneName
            )
        }
    }

    /// Writes Settings' "Last dictation" (`last-dictation.json` beside the bridge; never text).
    static func recordTelemetry(_ entry: KeyboardLastDictation, bridge: KeyboardBridge?) {
        KeyboardLastDictationTelemetry.record(entry, bridge: bridge)
    }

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
        var hubStatus: String?
        var hubMs: Int?
        var hubAsrMs: Int?
        var hubReason: String?
        #endif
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
        var capturedLevels: DictationAudioLevels?
        var rawCaptured = ""
        var formattedCaptured = ""
        var cleanedCaptured = ""
        var finished: Finished
        do {
            if shouldCaptureDiagnostics || context.measuresLevels {
                capturedLevels = await Task.detached(priority: .utility) {
                    DictationAudioLevels.measure(audioURL: url)
                }.value
            }
            let raw = try await recognize(url, audioSeconds: record.seconds, style: record.style, preferences: preferences, context: context, retry: retry, trace: &trace)
            rawCaptured = raw
            // Formatting is pure string work: off the main actor, so typing never stalls.
            let formatted = await Task.detached(priority: .userInitiated) {
                DictationFormatter.format(
                    raw,
                    style: record.style,
                    vocabulary: preferences.vocabulary,
                    options: preferences.formatting,
                    isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
                )
            }.value
            formattedCaptured = formatted
            var finalText = formatted
            let cleanupTier = preferences.hostCleanupTier
            let wantsInKeyboardCleanup = cleanupTier == .automatic || cleanupTier == .foundationModels
                || cleanupTier == .anthropicCloud || cleanupTier == .localTagger
            if !formatted.isEmpty, wantsInKeyboardCleanup {
                let shownNow = await MainActor.run { context.isKeyboardShown() }
                if retry {
                    trace.cleanup = "skipped"
                    trace.cleanupReason = "retry"
                } else if !shownNow {
                    // Keyboard already hid: persist held text immediately instead of risking suspension.
                    trace.cleanup = "skipped"
                    trace.cleanupReason = "hidden"
                } else {
                    let cleaned: KeyboardFoundationCleanup.Outcome
                    if cleanupTier == .foundationModels {
                        cleaned = await KeyboardFoundationCleanup.clean(
                            formatted,
                            style: record.style,
                            preferences: preferences,
                            isSearchOrURLField: context.isSearchOrURLField
                        )
                        trace.cleanupEngine = "apple-fm"
                    } else if cleanupTier != .localTagger,
                              let cloud = await KeyboardCloudCleanup.clean(
                                formatted,
                                style: record.style,
                                preferences: preferences,
                                isSearchOrURLField: context.isSearchOrURLField
                              ) {
                        cleaned = cloud
                        trace.cleanupEngine = preferences.hostCloudModel.rawValue
                    } else {
                        cleaned = await KeyboardTaggerCleanup.clean(
                            formatted,
                            style: record.style,
                            preferences: preferences,
                            isSearchOrURLField: context.isSearchOrURLField,
                            typingState: context.typingState
                        )
                        trace.cleanupEngine = "fast-local"
                    }
                    finalText = cleaned.text
                    trace.cleanup = cleaned.status
                    trace.cleanupMs = cleaned.milliseconds
                    trace.cleanupCold = cleaned.wasCold
                    trace.cleanupReason = cleaned.reason
                }
            }
            cleanedCaptured = finalText
            trace.result = finalText.isEmpty ? "empty" : "text"
            finished = Finished(outcome: finalText.isEmpty ? .nothingHeard : .text(finalText, style: record.style), keep: false)
        } catch is CancellationError {
            return nil
        } catch KeyboardSpeechEngine.Failure.empty {
            trace.result = "empty"
            finished = Finished(outcome: .nothingHeard, keep: false)
        } catch KeyboardSpeechEngine.Failure.needsApp {
            trace.reason = "apple speech model not installed"
            finished = Finished(outcome: .blocked(.speechModel), keep: true)
        } catch KeyboardSpeechEngine.Failure.unavailable {
            trace.reason = "apple speech unavailable"
            finished = Finished(outcome: .blocked(.captureUnavailable("Apple Speech isn't available in the keyboard")), keep: true)
        } catch {
            trace.reason = "failed"
            finished = Finished(outcome: .failed("Couldn't transcribe yet. Kept to try again"), keep: true)
        }
        let totalElapsedSec = Self.seconds(started.duration(to: .now))
        finished.engineID = trace.engine ?? "none"
        finished.engineLabel = engineLabel(trace.engine)
        finished.selectedLabel = selectedEngineLabel(preferences)
        finished.fallback = trace.fallback ?? (trace.engine == nil ? trace.reason : nil)
        finished.promptMode = trace.engine == KeyboardCohereNano.engineID ? (record.style == .verbatim ? "verbatim" : "clean") : nil
        finished.rawText = rawCaptured
        finished.formattedText = formattedCaptured
        finished.cleanedText = cleanedCaptured
        finished.levels = capturedLevels
        finished.cleanupTier = preferences.hostCleanupTier.rawValue
        finished.cleanupEngine = trace.cleanupEngine
        finished.cleanupStatus = trace.cleanup
        finished.cleanupMs = trace.cleanupMs
        finished.cleanupReason = trace.cleanupReason
        finished.totalMs = Int((totalElapsedSec * 1000).rounded())
        var fields: [(String, String?)] = [
            ("engine", trace.engine ?? "none"),
            ("result", trace.result),
            ("selected", trace.selected.rawValue),
            ("fallback", trace.fallback),
            ("reason", trace.reason),
            ("waited", trace.waited.map { KeyboardDiagnosticsLine.seconds(Self.seconds($0)) }),
            ("audio", KeyboardDiagnosticsLine.seconds(record.seconds, places: 1)),
            ("peakDBFS", retry ? nil : context.peakDBFS),
            ("flush", context.flush.map { KeyboardDiagnosticsLine.seconds($0) }),
            ("total", KeyboardDiagnosticsLine.seconds(Self.seconds(started.duration(to: .now)))),
            ("typing", context.typingState),
            ("typingReady", context.typingState == "loaded" ? "true" : "false"),
            ("pending", retry ? "retry" : nil),
            ("attempt", retry ? String(record.attempts) : nil),
            ("cleanup", trace.cleanup),
            ("cleanupEngine", trace.cleanupEngine),
            ("cleanupMs", trace.cleanupMs.map(String.init)),
            ("cleanupCold", trace.cleanupCold.map { $0 ? "true" : "false" }),
            ("cleanupReason", trace.cleanupReason),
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
        KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("dictation:", fields + KeyboardParakeet.memory().fields))
        return finished
    }

    /// The dictation's raw text: Parakeet or Cohere Nano in the keyboard when it's the engine and
    /// can take this recording, else Apple Speech. Empty text from the chosen model is silence
    /// (no engine returned empty text for any of the bench's 542 speech clips), never a reason to
    /// ask Apple Speech again. When the chosen model is still loading (or queued behind the typing
    /// model's load) and Apple Speech's model isn't installed, it waits for the load rather than
    /// lose the recording.
    private struct LocalRecognitionResult: Sendable {
        var text: String
        var engine: String
        var fallback: String?
        var waited: Duration?
    }

    @available(iOS 26.0, *)
    static func recognize(
        _ url: URL,
        audioSeconds: Double,
        style: DictationStyle = .polished,
        preferences: KeyboardPreferences,
        context: KeyboardTranscriptionContext,
        retry: Bool = false,
        trace: inout Trace
    ) async throws -> String {
        #if AFTERWORD_OWNER_BUILD
        if !retry,
           preferences.automaticEngine,
           !context.blocksCapture,
           let endpoint = context.hubEndpoint,
           await MainActor.run(body: { context.isKeyboardShown() }) {
            let abortGen = HubTranscriptionClient.shared.currentAbortGeneration()
            let raced = try await HubTranscriptionRacer.race(
                hubDeadline: HubTranscriptionClient.defaultPhoneDeadline,
                hub: {
                    if Task.isCancelled || HubTranscriptionClient.shared.currentAbortGeneration() != abortGen {
                        return .miss(reason: .cancelled, totalMs: 0)
                    }
                    guard audioSeconds <= Double(HubTranscriptionClient.keyboardMaxSeconds) else {
                        return .miss(reason: .tooLong, totalMs: 0)
                    }
                    // The clip's PCM (up to 300 s, ~9.2 MiB) only with room for it beside the local
                    // recognizer racing it; else straight to local.
                    let localHeadroom = preferences.warmEngine == .parakeet
                        ? KeyboardParakeetBudget.transcribeHeadroom(audioSeconds: min(audioSeconds, KeyboardParakeetBudget.longestAudio))
                        : CohereNanoKeyboardPolicy.transcribeHeadroom(audioSeconds: audioSeconds)
                    guard HubTranscriptionClient.keyboardHasRoomToUpload(
                        audioSeconds: audioSeconds, available: Int(os_proc_available_memory()), localHeadroom: localHeadroom
                    ) else {
                        return .miss(reason: .lowMemory, totalMs: 0)
                    }
                    let encoded: HubTranscriptionClient.AudioEncodeResult
                    do {
                        encoded = try HubTranscriptionClient.encodePCM16kInt16(
                            fromAudioFileURL: url,
                            maxBytes: HubTranscriptionClient.keyboardMaxPCMBytes
                        )
                    } catch {
                        return .miss(reason: .empty, totalMs: 0)
                    }
                    switch encoded {
                    case .pcm(let pcm):
                        return await HubTranscriptionClient.shared.transcribe(
                            pcm16kInt16: pcm,
                            endpoint: endpoint,
                            abortGeneration: abortGen
                        )
                    case .tooLong:
                        return .miss(reason: .tooLong, totalMs: 0)
                    case .empty:
                        return .miss(reason: .empty, totalMs: 0)
                    case .cancelled:
                        return .miss(reason: .cancelled, totalMs: 0)
                    }
                },
                local: {
                    try await recognizeLocal(url, audioSeconds: audioSeconds, style: style, preferences: preferences)
                }
            )
            switch raced {
            case .hub(let text, _, let asrMs, let totalMs):
                trace.engine = HubTranscriptionClient.hubCohere2BEngineID
                trace.fallback = nil
                trace.hubStatus = "hit"
                trace.hubMs = totalMs
                trace.hubAsrMs = asrMs
                return text
            case .local(let local, let hubAttempt):
                trace.engine = local.engine
                trace.fallback = local.fallback
                trace.waited = local.waited
                trace.hubStatus = hubAttempt.statusLabel
                trace.hubMs = hubAttempt.totalMs
                trace.hubReason = hubAttempt.missReason?.rawValue
                return local.text
            }
        }
        #endif
        let local = try await recognizeLocal(url, audioSeconds: audioSeconds, style: style, preferences: preferences)
        trace.engine = local.engine
        trace.fallback = local.fallback
        trace.waited = local.waited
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
                return LocalRecognitionResult(text: transcript.text, engine: KeyboardCohereNano.engineID, fallback: nil, waited: waited)
            case .failure(let unavailable):
                fallback = unavailable.reason
            }
        case .appleSpeech:
            break
        }
        let text = try await KeyboardSpeechEngine.transcribe(url, hints: preferences.vocabulary.recognitionHints)
        return LocalRecognitionResult(text: text, engine: "apple-speech", fallback: fallback, waited: waited)
    }

    nonisolated static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private func finishIdle() {
        retainedBridge = nil
        isCommitted = false
        isFinishing = false
        resetLivePreview()
        phase = .idle
    }

    // MARK: - Cleanup

    private func abandonCapture() {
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
    /// True when the active text field is a URL, email, search, code/SSH, or numeric field.
    let isSearchOrURLField: Bool
    /// Nothing of it may be kept (`KeyboardCapturePolicy`): true unless its field passed when it
    /// started, so a retried recording (its field unknown) is never kept.
    let blocksCapture: Bool
    /// Its loudness is measured (diagnostics or training keep it).
    let measuresLevels: Bool
    /// Non-PII UITextInputTraits summary ("kb=... ret=... content=...") for diagnostics.
    let fieldTraits: String?
    /// Checked right before LLM cleanup so a disappearing keyboard skips XPC and persists text fast.
    let isKeyboardShown: @MainActor @Sendable () -> Bool
    #if AFTERWORD_OWNER_BUILD
    /// Owner's paired M5 Hub endpoint (`Training/hub.json`) for live Cohere 2B race, nil during calibration.
    var hubEndpoint: TrainingHubEndpoint?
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
        let available = KeyboardLocalDictation.memoryHeadroom
        if !(KeyboardLocalDictation.allowsZeroHeadroom && available == 0), available < loadHeadroom {
            return "low_memory"
        }
        return nil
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
            let elapsed = started.duration(to: .now).components
            let ms = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
            Task { @MainActor in
                SharedSpeechModels.cleanupTaggerLoadGuard()?.end(loaded: loaded)
                KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("cleanup model:", [
                    ("result", loaded ? "loaded" : "failed"),
                    ("ms", String(ms)),
                ] + KeyboardParakeet.memory().fields))
            }
        }
        if !didStart { loads?.end(loaded: false) }
    }

    static func handleMemoryWarning() {
        tagger.unload()
    }

    static func clean(
        _ formatted: String,
        style: DictationStyle,
        preferences: KeyboardPreferences,
        isSearchOrURLField: Bool,
        typingState: String
    ) async -> KeyboardFoundationCleanup.Outcome {
        // The capture is over and the speech model is in memory: the moment to load, for this
        // dictation if it's quick enough, otherwise for the next.
        let blocker = loadBlocker(typingState: typingState)
        if !tagger.isLoaded, blocker == nil { prewarm(typingState: typingState) }
        if DictationCleanupSkipPolicy.shouldSkipLLM(
            text: formatted,
            style: style,
            isSecure: false,
            isSearchOrURLField: isSearchOrURLField
        ) {
            let reason = isSearchOrURLField ? "search_or_url_field" : (style == .verbatim ? "verbatim" : "short_clean")
            return .init(text: formatted, status: "skipped", milliseconds: 0, wasCold: nil, reason: reason)
        }
        guard isEligibleDevice else {
            return .init(text: formatted, status: "unavailable", milliseconds: 0, wasCold: nil, reason: "device_memory")
        }
        guard tagger.isInstalled else {
            return .init(text: formatted, status: "unavailable", milliseconds: 0, wasCold: nil, reason: "not_installed")
        }
        guard tagger.isLoaded else {
            return .init(text: formatted, status: "skipped", milliseconds: 0, wasCold: true, reason: blocker ?? "loading")
        }
        let available = KeyboardLocalDictation.memoryHeadroom
        if !(KeyboardLocalDictation.allowsZeroHeadroom && available == 0), available < runHeadroom {
            return .init(text: formatted, status: "skipped", milliseconds: 0, wasCold: nil, reason: "low_memory")
        }
        let started = ContinuousClock.now
        let cleaned = await tagger.cleanIfLoaded(
            formatted,
            casual: style == .casual,
            protectedTerms: preferences.vocabulary.recognitionHints,
            budget: 0.2
        )
        let elapsed = started.duration(to: .now).components
        let ms = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
        guard let cleaned else {
            return .init(text: formatted, status: "failed", milliseconds: ms, wasCold: false, reason: "tagger")
        }
        return KeyboardFoundationCleanup.acceptAndRestore(
            cleaned, formatted: formatted, style: style, preferences: preferences, ms: ms, wasCold: false
        )
    }
}

/// On-device Apple Foundation Models text cleanup directly inside the keyboard extension.
///
/// `FoundationModels.framework` runs out of process in Apple's system daemon (zero model weights
/// inside the keyboard's 177 MB Jetsam limit). Every call is guarded by memory headroom, smart
/// field/length skip rules (`DictationCleanupSkipPolicy`), locale support, prewarm-on-record, a
/// strict 1.5 s deadline race, `DictationCleanupGuard` acceptance check, post-LLM personal
/// dictionary & style enforcement, and deterministic fallback to the formatter's text.
enum KeyboardFoundationCleanup {
    struct Outcome: Sendable {
        let text: String
        /// "applied", "skipped", "timedOut", "failed", or "unavailable".
        let status: String
        let milliseconds: Int
        let wasCold: Bool?
        let reason: String?
    }

    /// Minimum free memory before invoking an out-of-process FoundationModels XPC request.
    private static let minAvailableBytes: UInt64 = 48 * 1024 * 1024
    /// Tight interactive ceiling so a cold/stalled model never holds up a dictation.
    private static let deadline: Duration = .milliseconds(1_500)
    /// Tracks whether this keyboard process has completed a FoundationModels call yet (for cold/warm logging).
    private static let hasWarmed = OSAllocatedUnfairLock(initialState: false)

    @MainActor
    static func prewarm(style: DictationStyle, preferences: KeyboardPreferences) {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *),
              case .available = SystemLanguageModel.default.availability else { return }
        let locale = preferences.formatting.language.map(Locale.init(identifier:)) ?? Locale.current
        guard SystemLanguageModel.default.supportsLocale(locale) else { return }
        let available = UInt64(os_proc_available_memory())
        let allowZero = KeyboardLocalDictation.allowsZeroHeadroom
        if !(allowZero && available == 0), available < minAvailableBytes { return }
        let request = DictationCleanupRequest(
            text: "",
            style: style,
            appBundleID: nil,
            vocabulary: preferences.vocabulary
        )
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let session = LanguageModelSession(instructions: built.systemPrompt)
        session.prewarm()
        #endif
    }

    static func clean(
        _ formatted: String,
        style: DictationStyle,
        preferences: KeyboardPreferences,
        isSearchOrURLField: Bool
    ) async -> Outcome {
        if DictationCleanupSkipPolicy.shouldSkipLLM(
            text: formatted,
            style: style,
            isSecure: false,
            isSearchOrURLField: isSearchOrURLField
        ) {
            let reason = isSearchOrURLField ? "search_or_url_field" : (style == .verbatim ? "verbatim" : "short_clean")
            return Outcome(text: formatted, status: "skipped", milliseconds: 0, wasCold: nil, reason: reason)
        }
        let available = await MainActor.run { KeyboardLocalDictation.memoryHeadroom }
        let allowZero = await MainActor.run { KeyboardLocalDictation.allowsZeroHeadroom }
        if !(allowZero && available == 0), available < minAvailableBytes {
            return Outcome(text: formatted, status: "skipped", milliseconds: 0, wasCold: nil, reason: "low_memory")
        }

        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *) else {
            return Outcome(text: formatted, status: "unavailable", milliseconds: 0, wasCold: nil, reason: "requires_ios26")
        }
        switch SystemLanguageModel.default.availability {
        case .available:
            break
        case .unavailable(let reason):
            let label: String = switch reason {
            case .appleIntelligenceNotEnabled: "apple_intelligence_off"
            case .deviceNotEligible: "device_not_eligible"
            case .modelNotReady: "model_not_ready"
            @unknown default: "unavailable"
            }
            return Outcome(text: formatted, status: "unavailable", milliseconds: 0, wasCold: nil, reason: label)
        }
        let locale = preferences.formatting.language.map(Locale.init(identifier:)) ?? Locale.current
        guard SystemLanguageModel.default.supportsLocale(locale) else {
            return Outcome(text: formatted, status: "skipped", milliseconds: 0, wasCold: nil, reason: "unsupported_locale")
        }

        let wasCold = hasWarmed.withLock { warmed -> Bool in
            let cold = !warmed
            return cold
        }
        let request = DictationCleanupRequest(
            text: formatted,
            style: style,
            appBundleID: nil,
            vocabulary: preferences.vocabulary
        )
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let started = ContinuousClock.now
        let raced = await race(instructions: built.systemPrompt, prompt: built.userPrompt, deadline: deadline)
        let elapsed = started.duration(to: .now).components
        let ms = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)

        switch raced {
        case .value(.success(let raw)):
            hasWarmed.withLock { $0 = true }
            let stripped = stripWrappers(raw)
            return acceptAndRestore(
                stripped,
                formatted: formatted,
                style: style,
                preferences: preferences,
                ms: ms,
                wasCold: wasCold
            )
        case .value(.failure(let error)):
            let ns = error as NSError
            return Outcome(text: formatted, status: "failed", milliseconds: ms, wasCold: wasCold, reason: "\(ns.domain):\(ns.code)")
        case .hidden:
            return Outcome(text: formatted, status: "skipped", milliseconds: ms, wasCold: wasCold, reason: "hidden")
        case .deadline:
            return Outcome(text: formatted, status: "timedOut", milliseconds: ms, wasCold: wasCold, reason: "deadline")
        }
        #else
        return Outcome(text: formatted, status: "unavailable", milliseconds: 0, wasCold: nil, reason: "no_framework")
        #endif
    }

    static func acceptAndRestore(
        _ candidate: String,
        formatted: String,
        style: DictationStyle,
        preferences: KeyboardPreferences,
        ms: Int,
        wasCold: Bool?
    ) -> Outcome {
        let verdict = DictationCleanupGuard.accepts(
            original: formatted,
            candidate: candidate,
            style: style,
            glossaryTerms: preferences.vocabulary.cleanedTerms,
            isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
        )
        guard verdict.accepted else {
            return Outcome(text: formatted, status: "failed", milliseconds: ms, wasCold: wasCold, reason: verdict.reason ?? "rejected")
        }
        let restored = preferences.vocabulary.restoringTermSpellings(
            in: candidate,
            preserveLowercase: preferences.formatting.preserveLowercaseTerms,
            joinSpokenIdentifiers: preferences.formatting.codeSymbols
        )
        let soundAlike = SoundAlikeSpelling.apply(
            preferences.vocabulary.cleanedTerms,
            to: restored,
            language: preferences.formatting.language,
            allowDistinctiveLowercaseTerms: preferences.formatting.preserveLowercaseTerms,
            isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
        )
        let styled = DictationFormatter.enforcePostCleanupStyle(
            soundAlike,
            original: formatted,
            style: style,
            options: preferences.formatting
        )
        return Outcome(text: styled.isEmpty ? formatted : styled, status: "applied", milliseconds: ms, wasCold: wasCold, reason: nil)
    }

    typealias DeadlineGate = DictationCleanupDeadlineGate

    #if canImport(FoundationModels)
    @available(iOS 26.0, *)
    private static func race(
        instructions: String,
        prompt: String,
        deadline: Duration
    ) async -> DeadlineGate.RaceResult {
        await DeadlineGate.race(deadline: deadline) {
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(to: prompt, options: GenerationOptions(temperature: 0.1))
            return response.content
        }
    }
    #endif

    static func stripWrappers(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), text.hasSuffix("```") {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count >= 3 {
                text = lines.dropFirst().dropLast().joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        for tag in ["<transcript>", "</transcript>", "<rewritten>", "</rewritten>"] {
            text = text.replacingOccurrences(of: tag, with: "")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Text-only BYOK cleanup directly inside the keyboard extension.
///
/// Reads the selected provider's API key from Afterword's shared Keychain access group
/// (`$(AppIdentifierPrefix)$(AFTERWORD_BUNDLE_ID)`, never App Group files or UserDefaults),
/// enforces `DictationCleanupSkipPolicy`, races HTTPS cleanup against a strict 2.0 s deadline,
/// validates output and restores spelling and style. Only Automatic can return nil, asking
/// the caller to run Fast Local when the key, the network or the provider is unavailable.
enum KeyboardCloudCleanup {
    private static let keychainService = "com.kmedved.afterword.dictation"
    private static let deadline: Duration = .milliseconds(2_000)
    private static let client = CloudCleanupClient()

    static func clean(
        _ formatted: String,
        style: DictationStyle,
        preferences: KeyboardPreferences,
        isSearchOrURLField: Bool
    ) async -> KeyboardFoundationCleanup.Outcome? {
        if DictationCleanupSkipPolicy.shouldSkipLLM(
            text: formatted,
            style: style,
            isSecure: false,
            isSearchOrURLField: isSearchOrURLField
        ) {
            let reason = isSearchOrURLField ? "search_or_url_field" : (style == .verbatim ? "verbatim" : "short_clean")
            return KeyboardFoundationCleanup.Outcome(
                text: formatted, status: "skipped", milliseconds: 0, wasCold: nil, reason: reason
            )
        }

        let model = preferences.hostCloudModel
        guard let apiKey = loadAPIKey(for: model.provider) else {
            if preferences.hostCleanupTier == .automatic { return nil }
            return KeyboardFoundationCleanup.Outcome(
                text: formatted, status: "skipped", milliseconds: 0, wasCold: nil, reason: "missing_key_\(model.provider.rawValue)"
            )
        }

        let request = DictationCleanupRequest(
            text: formatted,
            style: style,
            appBundleID: nil,
            vocabulary: preferences.vocabulary
        )
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let config = DictationCloudCleanupConfig(
            model: model,
            timeoutMs: 2_000,
            sendSurroundingContext: false
        )

        let started = ContinuousClock.now
        let raced = await race(prompt: built, apiKey: apiKey, config: config, deadline: deadline)
        let elapsed = started.duration(to: .now).components
        let ms = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)

        switch raced {
        case .value(.success(let raw)):
            let stripped = KeyboardFoundationCleanup.stripWrappers(raw)
            return KeyboardFoundationCleanup.acceptAndRestore(
                stripped,
                formatted: formatted,
                style: style,
                preferences: preferences,
                ms: ms,
                wasCold: nil
            )
        case .value(.failure(let error)):
            let reason: String
            if let cloudErr = error as? AnthropicCleanupError {
                switch cloudErr {
                case .missingAPIKey: reason = "missing_key"
                case .deniedApp: reason = "denied_app"
                case .secureTarget: reason = "secure_target"
                case .httpError(let code, _): reason = "http_\(code)"
                case .refused(let why): reason = "refused_\(why)"
                case .unexpectedStopReason(let why): reason = "stop_\(why)"
                case .emptyOutput: reason = "empty"
                case .invalidResponse: reason = "invalid_json"
                }
            } else {
                let ns = error as NSError
                reason = "\(ns.domain):\(ns.code)"
            }
            if preferences.hostCleanupTier == .automatic, !Task.isCancelled,
               AutomaticCleanupStage.isUnavailable(error) {
                // The dictation's own line reports Fast Local, so only this one shows a dead key.
                KeyboardDiagnostics.log.info(KeyboardDiagnosticsLine.render("cloud cleanup:", [
                    ("result", "unavailable"),
                    ("engine", model.rawValue),
                    ("reason", reason),
                    ("ms", String(ms)),
                ]))
                return nil
            }
            return KeyboardFoundationCleanup.Outcome(
                text: formatted, status: "failed", milliseconds: ms, wasCold: nil, reason: reason
            )
        case .hidden:
            return KeyboardFoundationCleanup.Outcome(
                text: formatted, status: "skipped", milliseconds: ms, wasCold: nil, reason: "hidden"
            )
        case .deadline:
            return KeyboardFoundationCleanup.Outcome(
                text: formatted, status: "timedOut", milliseconds: ms, wasCold: nil, reason: "deadline"
            )
        }
    }

    private static func loadAPIKey(for provider: DictationCloudProvider) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: provider.keychainAccount,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (key?.isEmpty == false) ? key : nil
    }

    private static func race(
        prompt: DictationCleanupPromptBuilder.BuiltPrompt,
        apiKey: String,
        config: DictationCloudCleanupConfig,
        deadline: Duration
    ) async -> KeyboardFoundationCleanup.DeadlineGate.RaceResult {
        await KeyboardFoundationCleanup.DeadlineGate.race(deadline: deadline) {
            try await client.cleanup(prompt: prompt, apiKey: apiKey, config: config)
        }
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
                let context = KeyboardTranscriptionContext(peak: nil, typingState: typingState, isSearchOrURLField: record.blocksCleanup)
                guard let finished = await KeyboardLocalDictation.transcribe(
                    url, record: record, preferences: preferences, context: context, retry: true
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
                if let finished = box.finished, case .text = finished.outcome {
                    settled(KeyboardLocalDictation.fallbackNotice(finished))
                } else {
                    settled(nil)
                }
            }
        )
        return task != nil
    }
}
