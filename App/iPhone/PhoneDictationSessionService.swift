import AfterwordCore
import AfterwordKeyboardKit
import AVFAudio
import Combine
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import os
import Security
import UIKit

/// The iPhone app's warm dictation session for the Afterword keyboard.
///
/// While warm, an `AVAudioEngine` keeps the microphone open (the app's `audio` background mode
/// keeps it running after you switch back to the app you were typing in), so a keyboard command
/// can start a dictation instantly even from the background. Commands arrive over the App Group
/// `KeyboardBridge` with a Darwin notification; state goes back as `KeyboardSnapshot` heartbeats
/// and the text as a `KeyboardResult`.
///
/// Dictation audio is never a recording: it goes to a temporary WAV, never `Recordings/`, the
/// `FileRecordingRepository`, or CloudKit, and is deleted as soon as it's transcribed. It is
/// transcribed right away with Apple Speech (default), the installed Parakeet model, or Cohere
/// Nano, never queued behind library jobs (Parakeet and Cohere Nano go through
/// `TranscriptionCoordinator`'s admission, so they fail fast instead of loading beside a library
/// model). A real recording always wins: starting one ends the warm session, and keyboard
/// commands during one are refused.
///
/// `afterword://keyboard/start` and `/record` links only open the microphone with the
/// keyboard's single-use `KeyboardHandoffIntent`, so no other app or web page can start one.
@MainActor
final class PhoneDictationSessionService: ObservableObject {
    @Published private(set) var state: KeyboardDictationState = .offline
    @Published private(set) var expiresAt: Date?
    @Published private(set) var lastMessage: String?
    /// Opt-in cleanup for warm-session dictations (`PhoneDictationCleanup`); `.rulesOnly` by default.
    @Published var cleanupTier: DictationCleanupTier = PhoneDictationCleanup.tier {
        didSet { PhoneDictationCleanup.tier = cleanupTier }
    }
    @Published private(set) var configuredCloudProviders = PhoneKeychainStore.configuredProviders()
    var hasAnthropicAPIKey: Bool { configuredCloudProviders.contains(.anthropic) }
    /// How the last warm-session dictation's cleanup went (nil until one ran with a tier on).
    @Published private(set) var lastCleanupOutcome: DictationCleanupOutcome?

    var isWarm: Bool { engine != nil }

    let bridge: KeyboardBridge?
    private let log: AppLog
    private let isRecordingLibraryAudio: () -> Bool
    private let isPlayingLibraryAudio: () -> Bool
    private let installedParakeetVariants: () -> Set<String>
    private let transcribeWithParakeet: (URL, Locale, String) async throws -> AfterwordCore.Transcript
    private let isCohereNanoInstalled: () -> Bool
    /// Returns the raw text.
    private let transcribeWithCohereNano: (URL) async throws -> String
    /// Called before the microphone opens: stops library playback, which the warm session
    /// never runs beside.
    private let onWillStartWarmSession: () -> Void

    private var engine: AVAudioEngine?
    private let writer = DictationTapWriter()
    private var commandObserver: KeyboardBridgeSignalObserver?
    private var preferencesObserver: KeyboardBridgeSignalObserver?
    /// Launch requests and keyboard commands run one at a time, in order: a Stop sent while a
    /// cold Start is still opening the microphone waits for it instead of being dropped.
    private var commandChain: Task<Void, Never>?
    private var pendingCommands = 0
    private var heartbeat: Timer?
    private var expiryTimer: Timer?
    private var interruptionObserver: NSObjectProtocol?
    private var configurationObserver: NSObjectProtocol?
    /// The dictation under way, with the engine (and Parakeet variant) `begin` checked: Stop
    /// transcribes with those, whatever Settings says by then.
    private var activeJob: (
        id: String, style: DictationStyle, document: UUID?, blocksCleanup: Bool, microphoneName: String?, whisperMode: Bool,
        engine: WarmSessionEngine, parakeetVariant: String
    )?
    private var recordingStartedAt: Date?
    /// Mic Calibration (CBT-75): the round's sentence for the dictation under way, the keyboard's
    /// tap (its start command's `sentAt`) to recording, and the AirPods link quality last seen.
    private var calibrationJob: (jobID: String, session: MicCalibrationSession, startDelayMs: Int?)?
    private var startCommandAt: Date?
    private var lastHQBluetooth: Bool?
    private var transcription: Task<Void, Never>?
    /// The last queued keyboard command handled (`KeyboardBridge.commands(after:)`).
    private var lastCommandID: String?
    private var messageAt: TimeInterval?
    /// Set while a dictation transcribes with the microphone already given back (an
    /// interruption, a route change, or playback): the session closes when it's delivered.
    private var closesAfterTranscription = false
    private var isOpeningSession = false
    /// Whether the currently open `AVAudioEngine` / `AVAudioSession` was configured for Whisper Mode.
    private var openedWithWhisperMode = false
    /// Active input port label reported by `AVAudioSession` (privacy-safe, e.g. "AirPods Pro").
    private var activeMicrophoneName: String?
    /// Dedicated serial queue for `AVAudioSession` activation/deactivation so synchronous
    /// CoreAudio XPC calls never block the main thread or interleave out of order.
    private nonisolated static let audioSessionQueue = DispatchQueue(
        label: "com.kmedved.afterword.dictation.audioSession",
        qos: .userInitiated
    )
    /// Monotonic counter bumped on every open/yield so a queued off-main deactivation can never
    /// deactivate an audio session that recording, playback, or a newer warm session just claimed.
    private let audioSessionGeneration = AudioSessionGeneration()

    private static let filePrefix = "afterword-dictation-"

    init(
        log: AppLog,
        isRecordingLibraryAudio: @escaping () -> Bool,
        isPlayingLibraryAudio: @escaping () -> Bool,
        installedParakeetVariants: @escaping () -> Set<String>,
        transcribeWithParakeet: @escaping (URL, Locale, String) async throws -> AfterwordCore.Transcript,
        isCohereNanoInstalled: @escaping () -> Bool,
        transcribeWithCohereNano: @escaping (URL) async throws -> String,
        onWillStartWarmSession: @escaping () -> Void
    ) {
        self.bridge = KeyboardBridge.shared()
        self.log = log
        self.isRecordingLibraryAudio = isRecordingLibraryAudio
        self.isPlayingLibraryAudio = isPlayingLibraryAudio
        self.installedParakeetVariants = installedParakeetVariants
        self.transcribeWithParakeet = transcribeWithParakeet
        self.isCohereNanoInstalled = isCohereNanoInstalled
        self.transcribeWithCohereNano = transcribeWithCohereNano
        self.onWillStartWarmSession = onWillStartWarmSession
        Self.sweepStaleFiles()
    }

    /// Starts listening for keyboard commands (Darwin notifications) and publishes the initial snapshot.
    func activate() {
        guard let bridge, commandObserver == nil else { return }
        // Commands queued before this launch were for a previous app process.
        lastCommandID = bridge.latestCommand()?.id
        commandObserver = KeyboardBridgeSignalObserver(.command) { [weak self] in
            MainActor.assumeIsolated { self?.handleQueuedCommands() }
        }
        preferencesObserver = KeyboardBridgeSignalObserver(.preferences) { [weak self] in
            MainActor.assumeIsolated { self?.preferencesChanged() }
        }
        publishSnapshot()
    }

    /// Keep Warm changed (here or in the keyboard): Off closes an idle session now; a shorter
    /// duration brings the expiry in. A dictation under way is never cut off (Off closes the
    /// session once it's delivered).
    private func preferencesChanged() {
        guard engine != nil else { return }
        if preferences.whisperMode != openedWithWhisperMode {
            // Re-open on the next dictation so AVAudioSession category options (HQ BT vs mixWithOthers)
            // match the updated Whisper Mode setting. Never interrupt an active dictation.
            if activeJob == nil, pendingCommands == 0 {
                stopWarmSession(reason: "whisper mode changed")
            }
            return
        }
        guard let duration = preferences.warmDuration.seconds, duration > 0 else {
            // Not while a request is between opening the microphone and starting its dictation.
            if activeJob == nil, pendingCommands == 0 { stopWarmSession(reason: "warm duration off") }
            return
        }
        let shortened = Date().addingTimeInterval(duration)
        if let expiresAt, expiresAt > shortened {
            self.expiresAt = shortened
            expiryTimer?.invalidate()
            scheduleExpiry(after: duration)
            publishSnapshot(signal: true)
        }
    }

    /// Runs `work` after every launch request and command before it has finished.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = commandChain
        pendingCommands += 1
        commandChain = Task { @MainActor [weak self] in
            await previous?.value
            await work()
            guard let self else { return }
            self.pendingCommands -= 1
            if self.pendingCommands == 0, self.activeJob == nil, self.engine != nil,
               self.preferences.warmDuration.seconds == nil || self.preferences.whisperMode != self.openedWithWhisperMode {
                self.preferencesChanged()
            }
        }
    }

    /// The keyboard's preferences, with a running Mic Calibration round's mode on top (CBT-75).
    var preferences: KeyboardPreferences {
        MicCalibration.effective(bridge?.preferences ?? .default, session: MicCalibrationSession.current())
    }

    // MARK: - Launch requests

    /// `afterword://keyboard/start` and `/record`: verify and consume the keyboard's single-use
    /// handoff, then warm the session (and record the keyboard's job). A link without a valid
    /// handoff never opens the microphone.
    func handle(_ request: KeyboardLaunchRequest) {
        guard let handoff = request.handoff else { return }
        guard let bridge else { return }
        // The link's own timestamp must be present and fresh, and match the handoff's.
        let verdict = bridge.consumeHandoff(id: handoff.id, kind: handoff.kind, requestedAt: request.requestedAt)
        guard case .accepted(let intent) = verdict else {
            log.warning("Refused an unauthorized keyboard link (\(String(describing: verdict)))")
            return
        }
        switch request {
        case .setup, .home:
            return
        case .startSession:
            enqueue { [weak self] in _ = await self?.startWarmSession(keepWarm: true) }
        case .startRecording(let jobID, _, let style):
            let style = style ?? preferences.style
            enqueue { [weak self] in
                guard let self else { return }
                guard WarmDictationPolicy.startDecision(
                    activeJobID: self.activeJob?.id,
                    requestedJobID: jobID,
                    isTranscribing: self.state == .transcribing
                ) == .begin else {
                    self.log.info("Keyboard dictation \(jobID) refused: another dictation is under way")
                    return
                }
                guard await self.startWarmSession(keepWarm: true, jobID: jobID) else { return }
                self.begin(jobID: jobID, style: style, document: intent.document, blocksCleanup: intent.blocksCleanup)
            }
        }
    }

    // MARK: - Warm session

    /// Opens the microphone and keeps it warm for the configured duration (Off still serves the
    /// dictation that asked for it, then closes). Checks the speech engine and the microphone
    /// permission first; neither problem ever opens the microphone.
    @discardableResult
    func startWarmSession(keepWarm: Bool, jobID: String? = nil) async -> Bool {
        guard !isRecordingLibraryAudio() else {
            fail("Afterword is recording", jobID: jobID)
            return false
        }
        if let problem = engineProblem() {
            fail(problem, jobID: jobID)
            return false
        }
        if engine != nil, jobID != nil {
            guard await speechModelReady(jobID: jobID) else { return false }
        }
        if engine == nil {
            guard !isOpeningSession else { return false }
            isOpeningSession = true
            defer { isOpeningSession = false }
            guard await speechModelReady(jobID: jobID) else { return false }
            guard await Self.microphoneAllowed() else {
                fail(WarmDictationPolicy.microphoneDeniedMessage, jobID: jobID)
                return false
            }
            // A recording may have started while the permission prompt was up.
            guard !isRecordingLibraryAudio() else {
                fail("Afterword is recording", jobID: jobID)
                return false
            }
            if engine != nil, jobID != nil {
                guard await speechModelReady(jobID: jobID) else { return false }
            }
            if engine == nil {
                // Library playback stops first; the warm session never plays under it.
                onWillStartWarmSession()
                guard !isPlayingLibraryAudio() else {
                    fail("Stop playback to dictate", jobID: jobID)
                    return false
                }
                do {
                    try await openEngine()
                } catch {
                    log.error("Keyboard warm session failed to start: \(error.localizedDescription)")
                    fail("Couldn't open the microphone", jobID: jobID)
                    return false
                }
                log.info("Keyboard warm session started")
            }
        }
        closesAfterTranscription = false
        if state == .offline || state == .failed { state = .ready }
        extendExpiry(keepWarm: keepWarm)
        startHeartbeat()
        publishSnapshot(signal: true)
        return true
    }

    /// Ends the warm session; a dictation under way is cancelled.
    func stopWarmSession(reason: String, deactivateAudioSession: Bool = true) {
        guard engine != nil || state != .offline || activeJob != nil else { return }
        // When yielding the AVAudioSession to library recording/playback (`deactivateAudioSession == false`),
        // never queue an async alert-preference reset that could race the incoming owner's configuration.
        cancelActiveJob(resetAlertPreference: deactivateAudioSession)
        closeSession(deactivateAudioSession: deactivateAudioSession)
        state = .offline
        publishSnapshot(signal: true)
        log.info("Keyboard warm session ended (\(reason))")
    }

    /// A real recording is starting: dictation gives the microphone back first.
    func yieldToRecording() {
        // Always cancel any queued off-main deactivation before library recording takes the session.
        _ = audioSessionGeneration.bump()
        guard engine != nil || activeJob != nil else { return }
        stopWarmSession(reason: "recording started", deactivateAudioSession: false)
    }

    /// Library playback is starting: the microphone closes, and a dictation under way is
    /// transcribed and delivered instead of lost.
    func yieldToPlayback() {
        // Always cancel any queued off-main deactivation before library playback takes the session.
        _ = audioSessionGeneration.bump()
        guard engine != nil || activeJob != nil else { return }
        releaseMicrophone(
            action: WarmDictationPolicy.interruptionAction(for: state),
            reason: "playback started",
            deactivateAudioSession: false
        )
    }

    /// The engine problem that stops a dictation before it records, if any (never a fallback).
    private func engineProblem() -> String? {
        let supportsAppleSpeech: Bool
        if #available(iOS 26.0, *) { supportsAppleSpeech = true } else { supportsAppleSpeech = false }
        return WarmDictationPolicy.engineProblem(
            preferences.warmEngine,
            supportsAppleSpeech: supportsAppleSpeech,
            parakeetVariant: preferences.parakeetVariant,
            installedParakeetVariants: installedParakeetVariants(),
            cohereNanoInstalled: isCohereNanoInstalled()
        )
    }

    /// Apple Speech (iOS 26+): its model for the dictation language must be on the device before
    /// anything records. A missing one starts installing now, and this dictation fails fast with
    /// a clear message instead of recording audio that can't be transcribed.
    private func speechModelReady(jobID: String?) async -> Bool {
        guard preferences.warmEngine == .appleSpeech else { return true }
        guard #available(iOS 26.0, *) else { return true }  // `engineProblem` reports it.
        switch await AppleSpeechTranscriptionEngine.modelReadiness(locale: Self.dictationLocale, installIfNeeded: true) {
        case .installed:
            return true
        case .installing:
            log.info("Keyboard dictation waits for Apple's speech model to install")
            fail("Downloading Apple's speech model; try again shortly", jobID: jobID)
        case .unsupportedLocale:
            fail("Apple Speech doesn't support this language", jobID: jobID)
        case .unavailable:
            fail("Apple Speech isn't available on this iPhone", jobID: jobID)
        }
        return false
    }

    private static let dictationLocale = Locale(identifier: "en_US")

    private static func microphoneAllowed() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return false
        }
    }

    private func extendExpiry(keepWarm: Bool) {
        expiryTimer?.invalidate()
        let duration = preferences.warmDuration.seconds
        guard keepWarm, let duration, duration > 0 else {
            // Off: stays open only for the dictation under way (closed after it finishes).
            expiresAt = Date().addingTimeInterval(KeyboardCommand.staleAfter)
            scheduleExpiry(after: KeyboardCommand.staleAfter)
            return
        }
        expiresAt = Date().addingTimeInterval(duration)
        scheduleExpiry(after: duration)
    }

    private func scheduleExpiry(after interval: TimeInterval) {
        expiryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.state == .recording || self.state == .transcribing || self.state == .starting {
                    // Never cut a dictation off here; the recording cap (`enforceRecordingCap`)
                    // bounds it. Check again shortly.
                    self.scheduleExpiry(after: 5)
                } else {
                    self.stopWarmSession(reason: "warm duration elapsed")
                }
            }
        }
    }

    private func openEngine() async throws {
        let openGen = audioSessionGeneration.bump()
        let whisperMode = preferences.whisperMode
        try await Self.activateAudioSession(
            whisperMode: whisperMode,
            expectedGeneration: openGen,
            generation: audioSessionGeneration,
            log: log
        )
        // Recording, playback, or another start may have taken the audio session while `setActive` ran.
        guard audioSessionGeneration.current() == openGen,
              !isRecordingLibraryAudio(),
              !isPlayingLibraryAudio(),
              engine == nil else {
            if audioSessionGeneration.current() == openGen {
                deactivateAudioSessionIfUnused()
            }
            throw CocoaError(.userCancelled)
        }
        do {
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw CocoaError(.featureUnsupported)
            }
            // Installed from the writer's nonisolated method, never a closure formed here: a
            // closure created in this @MainActor method would inherit main-actor isolation and
            // trap on CoreAudio's real-time thread.
            writer.installTap(on: input, format: format)
            engine.prepare()
            do {
                try engine.start()
            } catch {
                input.removeTap(onBus: 0)
                throw error
            }
            self.engine = engine
            self.openedWithWhisperMode = whisperMode
            logWarmRouteDiagnostics(tapFormat: format, whisperMode: whisperMode)
        } catch {
            // The session went active above; give it back unless Afterword's own recording or
            // playback holds it.
            deactivateAudioSessionIfUnused()
            throw error
        }
        observeAudioSession()
    }

    private nonisolated static func activateAudioSession(
        whisperMode: Bool,
        expectedGeneration: UInt64,
        generation: AudioSessionGeneration,
        log: AppLog
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            audioSessionQueue.async {
                // If library recording, playback, or another start already claimed the session while
                // this activation was queued, never overwrite their category or active state.
                guard generation.current() == expectedGeneration else {
                    continuation.resume(throwing: CocoaError(.userCancelled))
                    return
                }
                do {
                    let session = AVAudioSession.sharedInstance()
                    if whisperMode {
                        // In Whisper Mode, prefer full-bandwidth iOS 26+ Bluetooth HQ recording with
                        // HFP fallback and omit `.mixWithOthers` so iOS grants HQ Bluetooth capture;
                        // fall back cleanly to the standard mixable HFP category if rejected.
                        if #available(iOS 26.0, *) {
                            do {
                                try session.setCategory(
                                    .playAndRecord,
                                    mode: .default,
                                    options: [.bluetoothHighQualityRecording, .allowBluetoothHFP, .defaultToSpeaker]
                                )
                            } catch {
                                log.warning("Warm session HQ Bluetooth category failed, falling back to HFP: \(error.localizedDescription)")
                                try session.setCategory(
                                    .playAndRecord,
                                    mode: .default,
                                    options: [.mixWithOthers, .allowBluetoothHFP, .defaultToSpeaker]
                                )
                            }
                        } else {
                            do {
                                try session.setCategory(
                                    .playAndRecord,
                                    mode: .default,
                                    options: [.allowBluetoothHFP, .defaultToSpeaker]
                                )
                            } catch {
                                try session.setCategory(
                                    .playAndRecord,
                                    mode: .default,
                                    options: [.mixWithOthers, .allowBluetoothHFP, .defaultToSpeaker]
                                )
                            }
                        }
                    } else {
                        try session.setCategory(
                            .playAndRecord,
                            mode: .default,
                            options: [.mixWithOthers, .allowBluetoothHFP, .defaultToSpeaker]
                        )
                    }
                    guard generation.current() == expectedGeneration else {
                        continuation.resume(throwing: CocoaError(.userCancelled))
                        return
                    }
                    try session.setActive(true)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func logWarmRouteDiagnostics(tapFormat: AVAudioFormat?, whisperMode: Bool) {
        let session = AVAudioSession.sharedInstance()
        let inputPort = session.currentRoute.inputs.first
        activeMicrophoneName = AudioRouteDiagnostics.sanitize(inputPort?.portName)
        var hqSupported: Bool?
        var hqEnabled: Bool?
        if #available(iOS 26.0, *), let btExt = inputPort?.bluetoothMicrophoneExtension {
            hqSupported = btExt.highQualityRecording.isSupported
            hqEnabled = btExt.highQualityRecording.isEnabled
        }
        lastHQBluetooth = hqEnabled
        let diag = AudioRouteDiagnostics(
            surface: "iphone-warm",
            deviceName: inputPort?.portName,
            transport: inputPort?.portType.rawValue,
            hardwareSampleRate: session.sampleRate,
            tapSampleRate: tapFormat?.sampleRate,
            tapChannels: tapFormat.map { Int($0.channelCount) } ?? session.inputNumberOfChannels,
            inputLatencyMs: session.inputLatency * 1_000,
            ioBufferMs: session.ioBufferDuration * 1_000,
            btHighQualitySupported: hqSupported,
            btHighQualityEnabled: hqEnabled,
            whisperMode: whisperMode
        )
        log.info(diag.logLine)
    }

    private func setPrefersNoSystemAlertInterruptions(_ prefer: Bool) {
        let expected = audioSessionGeneration.current()
        let generation = audioSessionGeneration
        Self.audioSessionQueue.async {
            guard generation.current() == expected else { return }
            try? AVAudioSession.sharedInstance().setPrefersNoInterruptionsFromSystemAlerts(prefer)
        }
    }

    private func observeAudioSession() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let began = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                == AVAudioSession.InterruptionType.began.rawValue
            guard began else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.releaseMicrophone(action: WarmDictationPolicy.interruptionAction(for: self.state), reason: "audio interruption")
            }
        }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        }
    }

    /// The input route changed (headphones, Bluetooth, a call): the engine stopped and its tap
    /// is in the old format.
    private func handleConfigurationChange() {
        guard let engine else { return }
        let format = engine.inputNode.outputFormat(forBus: 0)
        let hasInput = format.sampleRate > 0 && format.channelCount > 0
        let action = WarmDictationPolicy.configurationChangeAction(state: state, hasInput: hasInput)
        log.info("Keyboard warm session audio route changed (\(String(describing: action)))")
        switch action {
        case .releaseMicrophone:
            // The input went away mid-transcription: the microphone closes, the transcription
            // carries on and is delivered.
            closeMicrophoneKeepingTranscription(reason: "no audio input")
        case .reinstallTap, .finishThenReinstall:
            if action == .finishThenReinstall { finish() }
            engine.inputNode.removeTap(onBus: 0)
            writer.installTap(on: engine.inputNode, format: format)
            engine.prepare()
            do {
                try engine.start()
                logWarmRouteDiagnostics(tapFormat: format, whisperMode: openedWithWhisperMode)
            } catch {
                log.warning("Keyboard warm session couldn't restart after a route change: \(error.localizedDescription)")
                releaseMicrophone(action: state == .transcribing ? .releaseMicrophone : .stopSession, reason: "route change")
            }
        case .stopSession:
            stopWarmSession(reason: "no audio input")
        case .finishThenStop:
            releaseMicrophone(action: .finishAndTranscribe, reason: "no audio input")
        }
    }

    /// Gives the microphone back. A recording is transcribed (and delivered) first; a
    /// transcription under way keeps running; the session then closes.
    private func releaseMicrophone(
        action: WarmDictationPolicy.InterruptionAction,
        reason: String,
        deactivateAudioSession: Bool = true
    ) {
        switch action {
        case .stopSession:
            stopWarmSession(reason: reason, deactivateAudioSession: deactivateAudioSession)
        case .finishAndTranscribe:
            finish()
            if transcription != nil {
                closeMicrophoneKeepingTranscription(reason: reason, deactivateAudioSession: deactivateAudioSession)
            } else {
                // Nothing to transcribe: close, keeping a "No speech heard" on screen.
                closeSession(deactivateAudioSession: deactivateAudioSession)
                if state != .failed { state = .offline }
                publishSnapshot(signal: true)
                log.info("Keyboard warm session ended (\(reason))")
            }
        case .releaseMicrophone:
            closeMicrophoneKeepingTranscription(reason: reason, deactivateAudioSession: deactivateAudioSession)
        }
    }

    private func closeMicrophoneKeepingTranscription(reason: String, deactivateAudioSession: Bool = true) {
        closesAfterTranscription = true
        closeEngine(deactivateAudioSession: deactivateAudioSession)
        expiryTimer?.invalidate()
        expiryTimer = nil
        expiresAt = nil
        publishSnapshot(signal: true)
        log.info("Keyboard warm session closed the microphone (\(reason)); the dictation is still transcribing")
    }

    private func closeSession(deactivateAudioSession: Bool = true) {
        closeEngine(deactivateAudioSession: deactivateAudioSession)
        expiryTimer?.invalidate()
        expiryTimer = nil
        heartbeat?.invalidate()
        heartbeat = nil
        expiresAt = nil
        closesAfterTranscription = false
    }

    private func closeEngine(deactivateAudioSession: Bool = true) {
        for observer in [interruptionObserver, configurationObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        interruptionObserver = nil
        configurationObserver = nil
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        openedWithWhisperMode = false
        if deactivateAudioSession {
            deactivateAudioSessionIfUnused()
        }
    }

    private func deactivateAudioSessionIfUnused() {
        guard WarmDictationPolicy.mayDeactivateAudioSession(
            isRecordingLibraryAudio: isRecordingLibraryAudio(),
            isPlayingLibraryAudio: isPlayingLibraryAudio()
        ) else { return }
        let expected = audioSessionGeneration.current()
        Self.deactivateAudioSessionOffMain(expectedGeneration: expected, generation: audioSessionGeneration)
    }

    private nonisolated static func deactivateAudioSessionOffMain(
        expectedGeneration: UInt64,
        generation: AudioSessionGeneration
    ) {
        audioSessionQueue.async {
            guard generation.current() == expectedGeneration else { return }
            let session = AVAudioSession.sharedInstance()
            try? session.setPrefersNoInterruptionsFromSystemAlerts(false)
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: - Commands

    /// Handles every queued command after the last one handled, oldest first, so a quick
    /// start-then-stop never loses the start.
    private func handleQueuedCommands() {
        guard let bridge else { return }
        for command in bridge.commands(after: lastCommandID) {
            lastCommandID = command.id
            guard !command.isStale() else { continue }
            enqueue { [weak self] in await self?.handle(command) }
        }
    }

    private func handle(_ command: KeyboardCommand) async {
        switch command.kind {
        case .start:
            // The keyboard's own clock at its tap: the start's delay includes the trip here (CBT-78).
            startCommandAt = Date(timeIntervalSince1970: min(command.sentAt, Date().timeIntervalSince1970))
            guard WarmDictationPolicy.startDecision(
                activeJobID: activeJob?.id,
                requestedJobID: command.jobID,
                isTranscribing: state == .transcribing
            ) == .begin else {
                log.info("Keyboard dictation \(command.jobID) refused: another dictation is under way")
                return
            }
            guard !isRecordingLibraryAudio() else {
                fail("Afterword is recording", jobID: command.jobID)
                return
            }
            if engine != nil, preferences.whisperMode != openedWithWhisperMode {
                // Reconfigure AVAudioSession category options if Whisper Mode changed while warm.
                closeEngine(deactivateAudioSession: true)
            }
            if engine != nil {
                guard await speechModelReady(jobID: command.jobID) else { return }
            } else {
                guard await startWarmSession(keepWarm: preferences.warmDuration.seconds != nil, jobID: command.jobID) else { return }
            }
            begin(jobID: command.jobID, style: command.style, document: command.document, blocksCleanup: command.blocksCleanup)
        case .stop:
            guard activeJob?.id == command.jobID else { return }
            finish()
        case .cancel:
            guard activeJob?.id == command.jobID, state == .recording || state == .transcribing else { return }
            cancelActiveJob()
            state = engine != nil ? .ready : .offline
            publishSnapshot(signal: true)
            // Keep Warm Off: the session was only open for this dictation.
            closeIfNotKeptWarm()
        }
    }

    private func begin(jobID: String, style: DictationStyle, document: UUID?, blocksCleanup: Bool = false) {
        switch WarmDictationPolicy.startDecision(activeJobID: activeJob?.id, requestedJobID: jobID, isTranscribing: state == .transcribing) {
        case .alreadyRunning:
            return
        case .busy:
            // Never fail (or replace) the dictation under way for a second one.
            log.info("Keyboard dictation \(jobID) refused: another dictation is under way")
            return
        case .begin:
            break
        }
        guard let engine else {
            fail("Couldn't open the microphone", jobID: jobID)
            return
        }
        if let problem = engineProblem() {
            fail(problem, jobID: jobID)
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.filePrefix)\(UUID().uuidString)")
            .appendingPathExtension("wav")
        guard writer.begin(url: url, format: engine.inputNode.outputFormat(forBus: 0)) else {
            fail("Couldn't record the dictation", jobID: jobID)
            return
        }
        let session = AVAudioSession.sharedInstance()
        let micName = AudioRouteDiagnostics.sanitize(session.currentRoute.inputs.first?.portName) ?? activeMicrophoneName
        activeMicrophoneName = micName
        let whisperMode = preferences.whisperMode
        if whisperMode {
            setPrefersNoSystemAlertInterruptions(true)
        }
        activeJob = (jobID, style, document, blocksCleanup, micName, whisperMode, preferences.warmEngine, preferences.parakeetVariant)
        recordingStartedAt = Date()
        let fromTapMs = startCommandAt.map { Int((Date().timeIntervalSince($0) * 1_000).rounded()) }
        startCommandAt = nil
        // The warm microphone is already running: recording starts as the command lands (CBT-78).
        log.info("Keyboard dictation recording \(fromTapMs.map { "\($0) ms" } ?? "?") after the keyboard's tap (mic \(micName ?? "?"))")
        calibrationJob = MicCalibrationSession.current().map { session in (jobID, session, fromTapMs) }
        state = .recording
        // Fast Local loads while the user speaks (a no-op once loaded, or on another tier).
        if !blocksCleanup, !whisperMode { PhoneDictationCleanup.prepareLocalTaggerIfSelected() }
        lastMessage = nil
        extendExpiry(keepWarm: preferences.warmDuration.seconds != nil)
        publishSnapshot(signal: true)
    }

    /// Stops at the recording cap: transcribes what was said, or discards silence.
    private func enforceRecordingCap() {
        guard state == .recording, let recordingStartedAt, let job = activeJob else { return }
        let elapsed = Date().timeIntervalSince(recordingStartedAt)
        switch WarmDictationPolicy.capAction(
            elapsed: elapsed,
            loudestPeak: writer.loudestPeak,
            whisperMode: job.whisperMode
        ) {
        case .keepRecording:
            return
        case .finish:
            log.info("Keyboard dictation reached the \(Int(WarmDictationPolicy.maxRecordingDuration)) s cap; transcribing")
            finish()
        case .cancelSilent:
            log.info("Keyboard dictation reached the cap without speech; discarded")
            cancelActiveJob()
            fail("No speech heard", jobID: job.id)
            closeIfNotKeptWarm()
        }
    }

    private func finish() {
        guard let job = activeJob, state == .recording else { return }
        let stoppedAt = ContinuousClock.now
        #if AFTERWORD_OWNER_BUILD
        let startedAt = recordingStartedAt ?? Date()
        #endif
        let captured = writer.end()
        if job.whisperMode {
            setPrefersNoSystemAlertInterruptions(false)
        }
        state = .transcribing
        recordingStartedAt = nil
        publishSnapshot(signal: true)
        let preferences = preferences
        // Mic Calibration: measured before transcription, reported (with the text) once it's out.
        let calibration = calibrationJob?.jobID == job.id ? calibrationJob : nil
        calibrationJob = nil
        let calibrationResult: MicCalibrationResult? = calibration.map { calibration in
            let lowBand = captured.flatMap { MicCalibrationSoundProfile.lowBandDB(audioURL: $0.url) }
            return MicCalibrationResult(
                clip: calibration.session.clipID, text: "", startDelayMs: calibration.startDelayMs,
                audioSeconds: captured?.duration,
                p90DBFS: captured.flatMap { DictationAudioLevels.measure(audioURL: $0.url)?.activeP90DBFS },
                lowBandDB: lowBand, micBySound: MicCalibrationSoundProfile.micBySound(lowBandDB: lowBand),
                hqBluetooth: lastHQBluetooth, engine: preferences.warmEngine.rawValue
            )
        }
        guard let captured, captured.duration >= WarmDictationPolicy.minimumDuration else {
            calibrationResult?.save()
            if let captured { try? FileManager.default.removeItem(at: captured.url) }
            activeJob = nil
            recordWarmTelemetry(
                engine: job.engine,
                parakeetVariant: job.parakeetVariant,
                microphoneName: job.microphoneName,
                whisperMode: job.whisperMode,
                audioSeconds: captured?.duration ?? 0,
                stopToFieldMs: nil,
                result: captured?.hadWriteErrors == true ? .failed : .nothingHeard
            )
            fail(captured?.hadWriteErrors == true ? "Couldn't record the dictation" : "No speech heard", jobID: job.id)
            closeIfNotKeptWarm()
            return
        }
        // Whisper Mode keeps the -60 dBFS digital-silence guard (`1e-3`) consistently across engines.
        if job.whisperMode, WarmDictationPolicy.isSilent(loudestPeak: captured.loudestPeak, whisperMode: true) {
            calibrationResult?.save()
            try? FileManager.default.removeItem(at: captured.url)
            activeJob = nil
            recordWarmTelemetry(
                engine: job.engine,
                parakeetVariant: job.parakeetVariant,
                microphoneName: job.microphoneName,
                whisperMode: true,
                audioSeconds: captured.duration,
                stopToFieldMs: nil,
                result: .nothingHeard
            )
            fail("No speech heard", jobID: job.id)
            closeIfNotKeptWarm()
            return
        }
        let cleanupTier = job.whisperMode ? .rulesOnly : PhoneDictationCleanup.tier
        let cloudConfig = PhoneDictationCleanup.cloudConfig
        // Finish and deliver even when the app goes to the background mid-transcription.
        let backgroundTask = WarmDictationBackgroundTask()
        transcription = Task { [weak self] in
            defer {
                try? FileManager.default.removeItem(at: captured.url)
                backgroundTask.end()
            }
            guard let self else { return }
            let outcome = await self.transcribe(
                captured.url, engine: job.engine, parakeetVariant: job.parakeetVariant, hints: preferences.vocabulary.recognitionHints
            )
            // Still this session's job (not cancelled, nor replaced) at every step until it's
            // published; until then it stays the active job, so nothing starts beside it.
            guard !Task.isCancelled, self.activeJob?.id == job.id else { return }
            var formatted: String?
            #if AFTERWORD_OWNER_BUILD
            var training: TrainingDictationRecord?
            #endif
            if case .success(let raw) = outcome {
                // Formatting is pure string work; keep it off the main actor.
                formatted = await Task.detached(priority: .userInitiated) {
                    DictationFormatter.format(
                        raw,
                        style: job.style,
                        vocabulary: preferences.vocabulary,
                        options: preferences.formatting,
                        isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
                    )
                }.value
                guard !Task.isCancelled, self.activeJob?.id == job.id else { return }
                #if AFTERWORD_OWNER_BUILD
                var record = TrainingDictationRecord(capturedAt: startedAt.timeIntervalSince1970, source: .iosWarmSession, rawText: raw)
                record.selectedEngine = job.engine.rawValue
                record.actualEngine = job.engine.rawValue
                // A write that failed left a gap in the clip: it's still transcribed, marked incomplete.
                if captured.hadWriteErrors { record.captureComplete = false }
                record.promptMode = job.whisperMode ? "whisper" : nil
                record.style = job.style.rawValue
                record.audioSeconds = captured.duration
                record.formattedText = formatted
                record.cleanupTier = cleanupTier.rawValue
                training = record
                #endif
                // Opt-in text-only cleanup, here in the host app only; any failure keeps the
                // formatter's text.
                // Never in a field that keeps dictation as heard (logins, URLs, search, terminals)
                // or in Whisper Mode (keeps cleanup conservative).
                if let text = formatted, !text.isEmpty, cleanupTier != .rulesOnly, !job.blocksCleanup {
                    let cleaned = await PhoneDictationCleanup.clean(
                        text,
                        style: job.style,
                        vocabulary: preferences.vocabulary,
                        tier: cleanupTier,
                        config: cloudConfig
                    )
                    guard !Task.isCancelled, self.activeJob?.id == job.id else { return }
                    if cleaned.outcome == .applied, job.style != .verbatim {
                        let restored = preferences.vocabulary.restoringTermSpellings(
                            in: cleaned.text,
                            preserveLowercase: preferences.formatting.preserveLowercaseTerms,
                            joinSpokenIdentifiers: preferences.formatting.codeSymbols
                        )
                        formatted = SoundAlikeSpelling.apply(
                            preferences.vocabulary.cleanedTerms,
                            to: restored,
                            language: preferences.formatting.language,
                            allowDistinctiveLowercaseTerms: preferences.formatting.preserveLowercaseTerms,
                            isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
                        )
                    } else {
                        formatted = cleaned.text
                    }
                    self.lastCleanupOutcome = cleaned.outcome
                    self.log.info("Keyboard dictation cleanup (\(cleanupTier.rawValue)): \(cleaned.outcome.rawValue) in \(cleaned.milliseconds) ms")
                    #if AFTERWORD_OWNER_BUILD
                    training?.cleanedText = formatted
                    training?.cleanupStatus = cleaned.outcome.rawValue
                    training?.cleanupMs = cleaned.milliseconds
                    #endif
                }
            }
            self.transcription = nil
            self.activeJob = nil
            let elapsed = stoppedAt.duration(to: .now)
            let stopToFieldMs = Int((Double(elapsed.components.seconds) * 1_000
                + Double(elapsed.components.attoseconds) / 1e15).rounded())
            switch outcome {
            case .success:
                guard let text = formatted, !text.isEmpty else {
                    calibrationResult?.save()
                    self.recordWarmTelemetry(
                        engine: job.engine,
                        parakeetVariant: job.parakeetVariant,
                        microphoneName: job.microphoneName,
                        whisperMode: job.whisperMode,
                        audioSeconds: captured.duration,
                        stopToFieldMs: nil,
                        result: .nothingHeard,
                        captureIncomplete: captured.hadWriteErrors
                    )
                    self.fail("No speech heard", jobID: job.id)
                    break
                }
                #if AFTERWORD_OWNER_BUILD
                // Training Capture: the clip waits (moved, not deleted) for the keyboard to say the
                // text went into a field capture allows; never from a search or URL field.
                var heard = calibrationResult
                heard?.text = text
                if !job.blocksCleanup, var record = training {
                    record.totalMs = stopToFieldMs
                    record.calibration = calibration?.session.trainingTag(heard)
                    PhoneTrainingCapture.stageWarm(record, audio: captured.url, jobID: job.id)
                }
                #else
                var heard = calibrationResult
                heard?.text = text
                #endif
                self.bridge?.publishResult(
                    KeyboardResult(jobID: job.id, text: text, style: job.style, source: .warmSession, document: job.document)
                )
                heard?.save()
                #if AFTERWORD_OWNER_BUILD
                // By then the keyboard has kept (or dropped) the clip: what changed goes to the hub.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(10))
                    PhoneTrainingCapture.send()
                }
                #endif
                self.recordWarmTelemetry(
                    engine: job.engine,
                    parakeetVariant: job.parakeetVariant,
                    microphoneName: job.microphoneName,
                    whisperMode: job.whisperMode,
                    audioSeconds: captured.duration,
                    stopToFieldMs: stopToFieldMs,
                    result: .held,
                    captureIncomplete: captured.hadWriteErrors
                )
                self.state = self.engine != nil ? .ready : .offline
                // Names the finished job, so the keyboard ties the result to its own dictation.
                self.publishSnapshot(signal: true, jobID: job.id)
            case .failure(let message):
                calibrationResult?.save()
                self.recordWarmTelemetry(
                    engine: job.engine,
                    parakeetVariant: job.parakeetVariant,
                    microphoneName: job.microphoneName,
                    whisperMode: job.whisperMode,
                    audioSeconds: captured.duration,
                    stopToFieldMs: nil,
                    result: .failed,
                    captureIncomplete: captured.hadWriteErrors
                )
                self.fail(message, jobID: job.id)
            }
            if self.closesAfterTranscription {
                self.closesAfterTranscription = false
                self.closeSession()
                if self.state != .failed { self.state = .offline }
                self.publishSnapshot(signal: true, jobID: job.id)
            } else {
                self.closeIfNotKeptWarm()
            }
        }
    }

    private func recordWarmTelemetry(
        engine: WarmSessionEngine,
        parakeetVariant: String,
        microphoneName: String?,
        whisperMode: Bool,
        audioSeconds: Double,
        stopToFieldMs: Int?,
        result: KeyboardLastDictation.Result,
        captureIncomplete: Bool = false
    ) {
        let engineID: String
        let engineLabel: String
        switch engine {
        case .cohereNano:
            engineID = "cohere-nano"
            engineLabel = WarmSessionEngine.cohereNano.displayName
        case .parakeet:
            engineID = parakeetVariant
            engineLabel = ParakeetModelCatalog.shortName(for: parakeetVariant)
        case .appleSpeech:
            engineID = "apple-speech"
            engineLabel = WarmSessionEngine.appleSpeech.displayName
        }
        var entry = KeyboardLastDictation(
            engineID: engineID,
            engineLabel: engineLabel,
            stopToFieldMs: stopToFieldMs,
            audioSeconds: audioSeconds,
            result: result,
            microphoneName: microphoneName,
            whisperMode: whisperMode ? true : nil
        )
        // A write that failed (numbers only, never text): Settings says "audio incomplete".
        if captureIncomplete { entry.captureIncomplete = true }
        KeyboardLastDictationTelemetry.record(entry, bridge: bridge)
    }

    /// Keep Warm Off (or Whisper Mode toggled mid-dictation): close the idle session so the next
    /// dictation re-opens with the updated `AVAudioSession` configuration.
    private func closeIfNotKeptWarm() {
        guard activeJob == nil else { return }
        if engine != nil, preferences.whisperMode != openedWithWhisperMode {
            stopWarmSession(reason: "whisper mode changed")
            return
        }
        guard preferences.warmDuration.seconds == nil else { return }
        stopWarmSession(reason: "warm duration off")
    }

    private func cancelActiveJob(resetAlertPreference: Bool = true) {
        if resetAlertPreference, activeJob?.whisperMode == true {
            setPrefersNoSystemAlertInterruptions(false)
        }
        transcription?.cancel()
        transcription = nil
        if let captured = writer.end() {
            try? FileManager.default.removeItem(at: captured.url)
        }
        activeJob = nil
        recordingStartedAt = nil
    }

    private enum TranscriptionOutcome {
        case success(String)
        case failure(String)
    }

    private func transcribe(_ url: URL, engine: WarmSessionEngine, parakeetVariant: String, hints: [String]) async -> TranscriptionOutcome {
        let locale = Locale(identifier: "en_US")
        do {
            switch engine {
            case .appleSpeech:
                guard #available(iOS 26.0, *) else {
                    return .failure(WarmDictationPolicy.appleSpeechNeedsIOS26Message)
                }
                let transcript = try await AppleSpeechTranscriptionEngine(automaticallyDownloadsModel: true, contextualStrings: hints)
                    .transcribe(recordingId: UUID(), audioURL: url, locale: locale)
                return .success(transcript.plainText)
            case .parakeet:
                // The keyboard's Parakeet model, the same one the keyboard loads in-process.
                let transcript = try await transcribeWithParakeet(url, locale, parakeetVariant)
                return .success(transcript.plainText)
            case .cohereNano:
                // The same model the keyboard loads in-process; English, whatever `locale` says.
                return .success(try await transcribeWithCohereNano(url))
            }
        } catch let error as TranscriptionCoordinator.WarmDictationError {
            return .failure(error.localizedDescription)
        } catch {
            log.warning("Keyboard dictation transcription failed: \(error.localizedDescription)")
            return .failure("Couldn't transcribe")
        }
    }

    // MARK: - Cleanup settings (host app & shared Keychain)

    /// Saves a BYOK provider API key to Afterword's shared Keychain access group (never the App
    /// Group files or UserDefaults). An empty key clears it.
    func saveCloudAPIKey(_ key: String, for provider: DictationCloudProvider) {
        PhoneKeychainStore.saveAPIKey(
            key,
            for: provider,
            synchronizable: PhoneDictationCleanup.cloudConfig.syncKeyInICloudKeychain
        )
        configuredCloudProviders = PhoneKeychainStore.configuredProviders()
    }

    func clearCloudAPIKey(for provider: DictationCloudProvider) {
        PhoneKeychainStore.deleteAPIKey(for: provider)
        configuredCloudProviders = PhoneKeychainStore.configuredProviders()
    }

    func updateCloudKeychainSync(_ synchronizable: Bool) {
        var config = PhoneDictationCleanup.cloudConfig
        config.syncKeyInICloudKeychain = synchronizable
        PhoneDictationCleanup.cloudConfig = config
        for provider in DictationCloudProvider.allCases {
            if let existing = PhoneKeychainStore.loadAPIKey(for: provider) {
                PhoneKeychainStore.saveAPIKey(existing, for: provider, synchronizable: synchronizable)
            }
        }
        configuredCloudProviders = PhoneKeychainStore.configuredProviders()
    }

    func saveAnthropicAPIKey(_ key: String) { saveCloudAPIKey(key, for: .anthropic) }
    func clearAnthropicAPIKey() { clearCloudAPIKey(for: .anthropic) }

    // MARK: - Snapshot

    private func fail(_ message: String, jobID: String? = nil) {
        // A failure for another job (a second start refused while one runs) never replaces the
        // dictation under way's state.
        guard WarmDictationPolicy.mayReportFailure(forJob: jobID, activeJobID: activeJob?.id) else {
            log.info("Keyboard dictation \(jobID ?? "request") refused: \(message)")
            return
        }
        lastMessage = message
        messageAt = Date().timeIntervalSince1970
        state = .failed
        publishSnapshot(signal: true, jobID: jobID)
        // Back to ready (or offline) once the keyboard has shown it.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.state == .failed else { return }
            self.state = self.engine != nil ? .ready : .offline
            self.publishSnapshot(signal: true)
        }
    }

    private func startHeartbeat() {
        guard heartbeat == nil else { return }
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private var lastHeartbeatWrite: TimeInterval = 0

    /// 10 Hz while recording (the keyboard's level meter), once a second otherwise.
    private func tick() {
        enforceRecordingCap()
        let now = Date().timeIntervalSince1970
        guard state == .recording || now - lastHeartbeatWrite >= 1 else { return }
        publishSnapshot()
    }

    private func publishSnapshot(signal: Bool = false, jobID: String? = nil) {
        guard let bridge else { return }
        let now = Date().timeIntervalSince1970
        lastHeartbeatWrite = now
        let working = engine != nil || state == .failed || state == .transcribing
        let snapshot = KeyboardSnapshot(
            state: state,
            heartbeat: working ? now : 0,
            expiresAt: expiresAt?.timeIntervalSince1970 ?? 0,
            recordingStartedAt: recordingStartedAt?.timeIntervalSince1970,
            audioLevel: state == .recording ? writer.takePeak() : 0,
            jobID: jobID ?? activeJob?.id,
            message: state == .failed ? lastMessage : nil,
            messageAt: state == .failed ? messageAt : nil,
            engine: preferences.warmEngine
        )
        bridge.writeSnapshot(snapshot)
        if signal { KeyboardBridgeSignal.snapshot.post() }
    }

    /// Deletes dictation WAVs a terminated app left behind.
    private static func sweepStaleFiles() {
        let directory = FileManager.default.temporaryDirectory
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(filePrefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

/// A `UIApplication` background task around one warm dictation's transcription, ended exactly
/// once (when it's delivered, or when iOS's time runs out).
@MainActor
private final class WarmDictationBackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "Afterword Warm Dictation") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// Writes the warm session's input tap to a temporary WAV while a dictation is under way, and
/// tracks its peak level. The tap runs on CoreAudio's real-time thread, so state is behind a
/// lock and the tap is installed from a nonisolated method (`installTap(on:format:)`).
final class DictationTapWriter: @unchecked Sendable {
    struct Captured {
        let url: URL
        let duration: TimeInterval
        let hadWriteErrors: Bool
        let loudestPeak: Float
    }

    private let lock = NSLock()
    private var file: AVAudioFile?
    private var url: URL?
    private var frames: AVAudioFramePosition = 0
    private var writeErrors = 0
    private var sampleRate: Double = 0
    private var peak: Float = 0
    private var loudest: Float = 0

    /// Installs the input tap from a nonisolated context, so Swift 6 never inherits
    /// `@MainActor` isolation into the real-time callback (which traps with
    /// `swift_task_reportUnexpectedExecutor`). Mirrors `AudioCaptureWriter.installTap(on:)`.
    nonisolated func installTap(on input: AVAudioInputNode, format: AVAudioFormat) {
        input.installTap(onBus: 0, bufferSize: 2_048, format: format) { [weak self] buffer, _ in
            self?.append(buffer)
        }
    }

    func begin(url: URL, format: AVAudioFormat) -> Bool {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        guard let file = try? AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        ) else { return false }
        lock.lock()
        self.file = file
        self.url = url
        frames = 0
        writeErrors = 0
        sampleRate = format.sampleRate
        peak = 0
        loudest = 0
        lock.unlock()
        return true
    }

    nonisolated func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { return }
        do {
            try file.write(from: buffer)
            // Only audio that reached the file counts toward the dictation's length.
            frames += AVAudioFramePosition(buffer.frameLength)
        } catch {
            writeErrors += 1
            return
        }
        if let channels = buffer.floatChannelData {
            let channelCount = max(1, Int(buffer.format.channelCount))
            let frameCount = Int(buffer.frameLength)
            var bufferPeak: Float = 0
            for ch in 0..<channelCount {
                let samples = channels[ch]
                for index in 0..<frameCount {
                    bufferPeak = max(bufferPeak, abs(samples[index]))
                }
            }
            peak = max(peak, bufferPeak)
            loudest = max(loudest, bufferPeak)
        }
    }

    /// The loudest sample since the last call (0…1).
    func takePeak() -> Float {
        lock.lock()
        defer { lock.unlock() }
        let value = min(1, peak)
        peak = 0
        return value
    }

    /// The loudest sample of the dictation under way (0…1).
    var loudestPeak: Float {
        lock.lock()
        defer { lock.unlock() }
        return min(1, loudest)
    }

    /// Closes the file; nil when no dictation was being written.
    func end() -> Captured? {
        lock.lock()
        defer { lock.unlock() }
        guard let url else { return nil }
        let captured = Captured(
            url: url,
            duration: sampleRate > 0 ? Double(frames) / sampleRate : 0,
            hadWriteErrors: writeErrors > 0,
            loudestPeak: min(1, loudest)
        )
        file = nil
        self.url = nil
        frames = 0
        writeErrors = 0
        loudest = 0
        return captured
    }
}

/// Thread-safe monotonic counter so off-main `AVAudioSession` deactivation skips when a newer
/// warm open, library recording, or library playback has already claimed the audio session.
private final class AudioSessionGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func bump() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        value &+= 1
        return value
    }

    func current() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

// MARK: - Opt-in warm-session cleanup (host app only)

/// Fast Local's model on this iPhone: the app downloads it on demand (30 MB, SHA-256 pinned)
/// into the App Group, where its warm session and the keyboard load it.
@MainActor
final class PhoneCleanupTaggerInstaller: ObservableObject {
    enum Status: Equatable {
        case unavailable
        case notInstalled
        case downloading(Double)
        case preparing
        case ready
        case failed(String)
    }

    static let shared = PhoneCleanupTaggerInstaller()

    @Published private(set) var status: Status
    private var task: Task<Void, Never>?

    private init() {
        guard let root = SharedSpeechModels.cleanupTaggerRoot else {
            status = .unavailable
            return
        }
        status = CleanupTaggerModel.isInstalled(root: root) ? .ready : .notInstalled
    }

    var statusText: String {
        switch status {
        case .unavailable: "Needs the App Group (a signed build)"
        case .notInstalled: "Not downloaded (30 MB)"
        case .downloading(let share): "Downloading… \(Int((share * 100).rounded()))%"
        case .preparing: "Preparing the model…"
        case .ready: "Ready (On-Device)"
        case .failed(let message): message
        }
    }

    /// Starts (or retries) the download; a no-op while one runs or once installed.
    func install() {
        guard task == nil, let root = SharedSpeechModels.cleanupTaggerRoot else { return }
        if CleanupTaggerModel.isInstalled(root: root) {
            status = .ready
            return
        }
        status = .downloading(0)
        task = Task { [weak self] in
            do {
                try await CleanupTaggerModel.install(
                    root: root,
                    progress: { share in
                        Task { @MainActor in
                            if case .downloading = self?.status { self?.status = .downloading(share) }
                        }
                    },
                    preparing: { Task { @MainActor in self?.status = .preparing } }
                )
                // A fresh install gets a fresh start in the keyboard.
                SharedSpeechModels.cleanupTaggerLoadGuard()?.forget()
                self?.status = .ready
                PhoneDictationCleanup.prepareLocalTaggerIfSelected()
            } catch is CancellationError {
                self?.status = .notInstalled
            } catch {
                self?.status = .failed(error.localizedDescription)
            }
            self?.task = nil
        }
    }

    /// Deletes the model; Fast Local keeps the formatter's text until it's back.
    func remove() {
        task?.cancel()
        task = nil
        SharedSpeechModels.cleanupTagger.unload()
        if let root = SharedSpeechModels.cleanupTaggerRoot {
            CleanupTaggerModel.remove(root: root)
        }
        status = SharedSpeechModels.cleanupTaggerRoot == nil ? .unavailable : .notInstalled
    }
}

/// Opt-in cleanup for iPhone warm-session dictation: on-device Apple Foundation Models
/// (`SystemLanguageModel.default`, which runs out of process) or text-only BYOK Cloud AI
/// (Google Gemini, Anthropic Claude, or OpenAI).
///
/// API keys stay strictly in Afterword's shared Keychain access group (never the App Group
/// files, UserDefaults, logs, or CloudKit), so both the warm session and the keyboard extension
/// (when Full Access is enabled) can invoke the user's selected cloud model.
///
/// `.rulesOnly` (the default) keeps the formatter's text. Another tier races its stage against a
/// deadline and falls back to the formatter's text, deterministically, on a timeout, refusal,
/// being offline, a missing key, or the model being unavailable. Only text is ever sent (never
/// audio), without surrounding text, and `.verbatim` dictations are never rewritten. iOS shows no
/// third-party keyboard in secure fields and tells it nothing about the host app, so the opt-in
/// covers every app the keyboard types into.
enum PhoneDictationCleanup {
    /// Loads Fast Local's model ahead of a dictation when it's the tier (a no-op once loaded).
    static func prepareLocalTaggerIfSelected() {
        guard tier == .localTagger else { return }
        SharedSpeechModels.cleanupTagger.prepare()
    }

    /// Tiers the iPhone offers (no local LLM endpoint).
    static let supportedTiers: [DictationCleanupTier] = [.rulesOnly, .localTagger, .foundationModels, .anthropicCloud]

    private static let tierKey = "AfterwordPhoneDictationCleanupTier"
    private static let cloudConfigKey = "AfterwordPhoneDictationCloudCleanup"

    static var tier: DictationCleanupTier {
        get {
            let stored = UserDefaults.standard.string(forKey: tierKey).flatMap(DictationCleanupTier.init(rawValue:))
            return stored.flatMap { supportedTiers.contains($0) ? $0 : nil } ?? .localTagger
        }
        set {
            UserDefaults.standard.set(supportedTiers.contains(newValue) ? newValue.rawValue : DictationCleanupTier.localTagger.rawValue, forKey: tierKey)
        }
    }

    /// Model and timeout for Claude cleanup. Surrounding text is never sent from the iPhone.
    static var cloudConfig: DictationCloudCleanupConfig {
        get {
            var config = UserDefaults.standard.data(forKey: cloudConfigKey)
                .flatMap { try? JSONDecoder().decode(DictationCloudCleanupConfig.self, from: $0) }
                ?? DictationCloudCleanupConfig()
            config.sendSurroundingContext = false
            return config
        }
        set {
            var config = newValue
            config.sendSurroundingContext = false
            if let data = try? JSONEncoder().encode(config) {
                UserDefaults.standard.set(data, forKey: cloudConfigKey)
            }
        }
    }

    struct Result: Sendable {
        var text: String
        var outcome: DictationCleanupOutcome
        var milliseconds: Int
    }

    /// `formatted` cleaned up by `tier`, or `formatted` itself when the tier is off, the style is
    /// verbatim, or the stage fails or misses its deadline.
    static func clean(
        _ formatted: String,
        style: DictationStyle,
        vocabulary: DictationVocabulary,
        tier: DictationCleanupTier,
        config: DictationCloudCleanupConfig,
        apiKeyProvider: @escaping @Sendable (DictationCloudProvider) -> String? = { PhoneKeychainStore.loadAPIKey(for: $0) }
    ) async -> Result {
        let trimmed = formatted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !DictationCleanupSkipPolicy.shouldSkipLLM(text: trimmed, style: style),
              let resolved = stage(for: tier, config: config, apiKeyProvider: apiKeyProvider) else {
            return Result(text: formatted, outcome: .skipped, milliseconds: 0)
        }
        let request = DictationCleanupRequest(
            text: trimmed,
            style: style,
            appBundleID: nil,
            vocabulary: vocabulary
        )
        let clock = ContinuousClock()
        let start = clock.now
        let raced = await race(resolved.stage, request: request, deadline: resolved.deadline)
        let elapsed = start.duration(to: clock.now).components
        let milliseconds = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
        switch raced {
        case .some(.success(let text)):
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard DictationCleanupGuard.accepts(
                original: trimmed,
                candidate: cleaned,
                style: style,
                glossaryTerms: vocabulary.cleanedTerms,
                isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
            ).accepted else {
                return Result(text: formatted, outcome: .failed, milliseconds: milliseconds)
            }
            let restored = vocabulary.restoringTermSpellings(in: cleaned)
            let soundAlike = SoundAlikeSpelling.apply(
                vocabulary.cleanedTerms,
                to: restored,
                isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
            )
            let styled = DictationFormatter.enforcePostCleanupStyle(
                soundAlike,
                original: formatted,
                style: style,
                options: .standard
            )
            return Result(text: styled.isEmpty ? formatted : styled, outcome: .applied, milliseconds: milliseconds)
        case .some(.failure):
            return Result(text: formatted, outcome: .failed, milliseconds: milliseconds)
        case .none:
            return Result(text: formatted, outcome: .timedOut, milliseconds: milliseconds)
        }
    }

    static func stage(
        for tier: DictationCleanupTier,
        config: DictationCloudCleanupConfig,
        apiKeyProvider: @escaping @Sendable (DictationCloudProvider) -> String?
    ) -> (stage: any DictationCleanupStage, deadline: Duration)? {
        let timeout = Duration.milliseconds(config.effectiveTimeoutMs)
        switch tier {
        case .rulesOnly, .localLLM:
            return nil
        case .localTagger:
            // Fails open (keeps the formatter's text) until the model is downloaded and loaded.
            let tagger = SharedSpeechModels.cleanupTagger
            guard tagger.isInstalled else { return nil }
            tagger.prepare()
            return (CleanupTaggerStage(tagger: tagger), CleanupTaggerStage.deadline)
        case .automatic, .foundationModels:
            guard foundationModelsAvailability().available else { return nil }
            // The on-device model's first token can take a moment after a cold start.
            return (PhoneFoundationModelsCleanupStage(), max(timeout, .milliseconds(3_500)))
        case .anthropicCloud:
            return (PhoneCloudCleanupStage(config: config, apiKeyProvider: apiKeyProvider), timeout)
        }
    }

    static func foundationModelsAvailability() -> (available: Bool, label: String) {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return (true, "Ready (On-Device)")
            case .unavailable(let reason):
                switch reason {
                case .appleIntelligenceNotEnabled: return (false, "Turn on Apple Intelligence in Settings")
                case .deviceNotEligible: return (false, "This iPhone doesn't support Apple Intelligence")
                case .modelNotReady: return (false, "Downloading the on-device model…")
                @unknown default: return (false, "Unavailable on this iPhone")
                }
            }
        }
        #endif
        return (false, "Requires iOS 26")
    }

    /// The stage's result, or nil when `deadline` passed (or the caller was cancelled) first.
    /// A stage that overruns is cancelled and never awaited, so it can't hold up the dictation.
    private static func race(
        _ stage: any DictationCleanupStage,
        request: DictationCleanupRequest,
        deadline: Duration
    ) async -> Swift.Result<String, any Error>? {
        let race = CleanupDeadlineRace()
        let work = Task {
            do {
                race.deliver(.success(try await stage.cleanup(request)))
            } catch {
                race.deliver(.failure(error))
            }
        }
        let timer = Task {
            try? await Task.sleep(for: deadline)
            race.deliver(nil)
        }
        let result = await withTaskCancellationHandler {
            await race.value()
        } onCancel: {
            race.deliver(nil)
        }
        work.cancel()
        timer.cancel()
        return result
    }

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

/// The first of the stage's result, the deadline, or cancellation wins; the rest are ignored.
private final class CleanupDeadlineRace: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Swift.Result<String, any Error>?, Never>?
        var decided = false
        var value: Swift.Result<String, any Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func deliver(_ value: Swift.Result<String, any Error>?) {
        let continuation: CheckedContinuation<Swift.Result<String, any Error>?, Never>? = state.withLockUnchecked { state in
            guard !state.decided else { return nil }
            state.decided = true
            state.value = value
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(returning: value)
    }

    func value() async -> Swift.Result<String, any Error>? {
        await withCheckedContinuation { continuation in
            let decided: (Bool, Swift.Result<String, any Error>?) = state.withLockUnchecked { state in
                if state.decided { return (true, state.value) }
                state.continuation = continuation
                return (false, nil)
            }
            if decided.0 { continuation.resume(returning: decided.1) }
        }
    }
}

/// On-device cleanup with Apple Foundation Models; never touches the network.
struct PhoneFoundationModelsCleanupStage: DictationCleanupStage {
    var displayName: String { "On-Device AI" }

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, *), case .available = SystemLanguageModel.default.availability else {
            throw PhoneCleanupError.unavailable
        }
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let session = LanguageModelSession(instructions: built.systemPrompt)
        let response = try await session.respond(to: built.userPrompt, options: GenerationOptions(temperature: 0.1))
        let cleaned = PhoneDictationCleanup.stripWrappers(response.content)
        guard !cleaned.isEmpty else { throw PhoneCleanupError.emptyResponse }
        return cleaned
        #else
        throw PhoneCleanupError.unavailable
        #endif
    }
}

/// Opt-in text-only multi-provider BYOK cloud cleanup with the user's own key (Keychain only).
struct PhoneCloudCleanupStage: DictationCleanupStage {
    var displayName: String { config.model.provider.shortName }

    let config: DictationCloudCleanupConfig
    let apiKeyProvider: @Sendable (DictationCloudProvider) -> String?
    var client = CloudCleanupClient()

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        guard !request.isSecureTarget else { throw AnthropicCleanupError.secureTarget }
        guard let apiKey = apiKeyProvider(config.model.provider), !apiKey.isEmpty else {
            throw AnthropicCleanupError.missingAPIKey
        }
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let text = try await client.cleanup(prompt: built, apiKey: apiKey, config: config)
        return PhoneDictationCleanup.stripWrappers(text)
    }
}

enum PhoneCleanupError: Error {
    case unavailable
    case emptyResponse
}

/// BYOK provider API keys for warm-session and in-keyboard cleanup, stored in Afterword's
/// shared Keychain access group (`$(AppIdentifierPrefix)$(AFTERWORD_BUNDLE_ID)`). Uses the
/// exact same service and per-provider account names as the Mac app so keys synced via iCloud
/// Keychain work seamlessly across Mac, iPhone, and the iPhone Keyboard.
/// Never stored in `UserDefaults`, App Group files, preferences, logs, or CloudKit.
enum PhoneKeychainStore {
    private static let service = "com.kmedved.afterword.dictation"

    static func loadAPIKey(for provider: DictationCloudProvider) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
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

    static func hasAPIKey(for provider: DictationCloudProvider) -> Bool {
        loadAPIKey(for: provider) != nil
    }

    static func configuredProviders() -> Set<DictationCloudProvider> {
        Set(DictationCloudProvider.allCases.filter { hasAPIKey(for: $0) })
    }

    @discardableResult
    static func saveAPIKey(_ rawKey: String, for provider: DictationCloudProvider, synchronizable: Bool) -> Bool {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        deleteAPIKey(for: provider)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return true }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.keychainAccount,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!,
            // Warm sessions and keyboard dictations may run right after unlock or in background.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
            kSecValueData as String: data,
        ]
        return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
    }

    static func deleteAPIKey(for provider: DictationCloudProvider) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.keychainAccount,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func loadAnthropicAPIKey() -> String? { loadAPIKey(for: .anthropic) }
    static func hasAnthropicAPIKey() -> Bool { hasAPIKey(for: .anthropic) }
    @discardableResult
    static func saveAnthropicAPIKey(_ rawKey: String, synchronizable: Bool) -> Bool {
        saveAPIKey(rawKey, for: .anthropic, synchronizable: synchronizable)
    }
    static func deleteAnthropicAPIKey() { deleteAPIKey(for: .anthropic) }
}
