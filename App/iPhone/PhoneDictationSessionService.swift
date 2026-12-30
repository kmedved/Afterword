import AfterwordCore
import AfterwordKeyboardKit
import AVFAudio
import Combine
import Foundation
import os
import UIKit

/// The iPhone app's warm dictation session for the Afterword keyboard.
///
/// While warm, an `AVAudioEngine` keeps the microphone open (the app's `audio` background mode
/// keeps it running after you switch back to the app you were typing in), so a keyboard command
/// can start a dictation instantly even from the background. Commands arrive over the App Group
/// `KeyboardBridge` with a Darwin notification; state goes back as `KeyboardSnapshot` heartbeats
/// and the text as a `KeyboardResult`.
///
/// Dictation audio is never a recording: it goes to its own folder (`WarmDictationRecovery.folder`),
/// never `Recordings/`, the `FileRecordingRepository`, or CloudKit, and is deleted once the keyboard
/// can read its text. It is transcribed right away with Apple Speech (default), the installed
/// Parakeet model, or Cohere Nano, never queued behind library jobs (Parakeet and Cohere Nano go
/// through `TranscriptionCoordinator`'s admission, so they fail fast instead of loading beside a
/// library model). One that can't be transcribed goes to the keyboard, which tries again with its own
/// engine, or stays here for Afterword's notice (`WarmDictationRecovery`). A real recording always
/// wins: starting one ends the warm session, and keyboard commands during one are refused.
///
/// An `afterword://keyboard/record` link only opens the microphone with the keyboard's single-use
/// `KeyboardHandoffIntent`, so no other app or web page can start one.
@MainActor
@Observable
final class PhoneDictationSessionService {
    private(set) var state: KeyboardDictationState = .offline
    private(set) var expiresAt: Date?
    private(set) var lastMessage: String?

    var isWarm: Bool { engine != nil }

    let bridge: KeyboardBridge?
    let recovery: WarmDictationRecovery
    private let log: AppLog
    private let isRecordingLibraryAudio: () -> Bool
    private let isPlayingLibraryAudio: () -> Bool
    private let installedParakeetVariants: () -> Set<String>
    private let transcribeWithParakeet: (URL, Locale, String) async throws -> AfterwordCore.Transcript
    private let isCohereNanoInstalled: () -> Bool
    /// Returns the raw text; `true`: every word as said, fillers included (Verbatim).
    private let transcribeWithCohereNano: (URL, Bool) async throws -> String
    /// Called before the microphone opens: stops library playback, which the warm session
    /// never runs beside.
    private let onWillStartWarmSession: () -> Void

    private var engine: AVAudioEngine?
    private let writer = DictationTapWriter()
    private var commandObserver: KeyboardBridgeSignalObserver?
    /// Launch requests and keyboard commands run one at a time, in order: a Stop sent while a
    /// cold Start is still opening the microphone waits for it instead of being dropped.
    private var commandChain: Task<Void, Never>?
    private var heartbeat: Timer?
    private var expiryTimer: Timer?
    private var interruptionObserver: NSObjectProtocol?
    private var configurationObserver: NSObjectProtocol?
    /// The dictation under way, with the engine (and Parakeet variant) `begin` checked: Stop
    /// transcribes with those, whatever Settings says by then.
    private var activeJob: (
        id: String, style: DictationStyle, document: UUID?, blocksCleanup: Bool, microphoneName: String?,
        engine: WarmSessionEngine, parakeetVariant: String, record: KeyboardPendingRecording,
        textBefore: String?, textAfter: String?, selectedText: String?
    )?
    #if AFTERWORD_OWNER_BUILD
    /// The dictation under way, on its way to the hub while it's spoken. Nil when the hub may not hear it.
    private var hubStream: HubStreamingSession?
    #endif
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

    init(
        log: AppLog,
        isRecordingLibraryAudio: @escaping () -> Bool,
        isPlayingLibraryAudio: @escaping () -> Bool,
        installedParakeetVariants: @escaping () -> Set<String>,
        transcribeWithParakeet: @escaping (URL, Locale, String) async throws -> AfterwordCore.Transcript,
        isCohereNanoInstalled: @escaping () -> Bool,
        transcribeWithCohereNano: @escaping (URL, Bool) async throws -> String,
        onWillStartWarmSession: @escaping () -> Void
    ) {
        bridge = KeyboardBridge.shared()
        // The keyboard transcribes recordings kept to try again only from iOS 26.
        let keyboardCanRetry: Bool
        if #available(iOS 26.0, *) { keyboardCanRetry = true } else { keyboardCanRetry = false }
        recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: keyboardCanRetry)
        self.log = log
        self.isRecordingLibraryAudio = isRecordingLibraryAudio
        self.isPlayingLibraryAudio = isPlayingLibraryAudio
        self.installedParakeetVariants = installedParakeetVariants
        self.transcribeWithParakeet = transcribeWithParakeet
        self.isCohereNanoInstalled = isCohereNanoInstalled
        self.transcribeWithCohereNano = transcribeWithCohereNano
        self.onWillStartWarmSession = onWillStartWarmSession
    }

    /// Starts listening for keyboard commands (Darwin notifications) and publishes the initial snapshot.
    func activate() {
        guard let bridge, commandObserver == nil else { return }
        // The Private section starts locked: an Afterword that was ended with it open left this.
        bridge.setPrivateField(until: nil)
        // Commands queued before this launch were for a previous app process.
        lastCommandID = bridge.latestCommand()?.id
        commandObserver = KeyboardBridgeSignalObserver(.command) { [weak self] in
            MainActor.assumeIsolated { self?.handleQueuedCommands() }
        }
        publishSnapshot()
    }

    /// Runs `work` after every launch request and command before it has finished.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = commandChain
        commandChain = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    /// The keyboard's preferences, with a running Mic Calibration round's mode on top (CBT-75).
    var preferences: KeyboardPreferences {
        MicCalibration.effective(bridge?.preferences ?? .default, session: MicCalibrationSession.current())
    }

    /// `preferences` for one dictation: a private one's leave nothing for another device to do.
    private func preferences(isPrivate: Bool) -> KeyboardPreferences {
        isPrivate ? preferences.onThisDeviceOnly : preferences
    }

    /// The Private section closed: nothing said in it can be typed, pasted or shown any more, here or by the keyboard. One
    /// still being spoken stops. Audio whose text went nowhere stays on this iPhone, to try again once the section is
    /// open, for a day at most (`WarmDictationRecovery`).
    func forgetPrivateDictation() {
        bridge?.setPrivateField(until: nil)
        recovery.forgetPrivateText()
        if activeJob?.record.isPrivate == true { finish() }
    }

    // MARK: - Launch requests

    /// `afterword://keyboard/record`: verify and consume the keyboard's single-use handoff, then
    /// warm the session and record the keyboard's job. A link without a valid handoff never opens
    /// the microphone.
    func handle(_ request: KeyboardLaunchRequest) {
        guard case .startRecording(let jobID, let requestedAt, let style) = request, let bridge else { return }
        // The link's own timestamp must be present and fresh, and match the handoff's.
        let verdict = bridge.consumeHandoff(id: jobID, requestedAt: requestedAt)
        guard case .accepted(let intent) = verdict else {
            log.warning("Refused an unauthorized keyboard link (\(String(describing: verdict)))")
            return
        }
        let recordingStyle = style ?? preferences.style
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
            guard await self.startWarmSession(jobID: jobID) else { return }
            self.begin(
                jobID: jobID, style: recordingStyle, document: intent.document, blocksCleanup: intent.blocksCleanup,
                textBefore: intent.textBefore, textAfter: intent.textAfter, selectedText: intent.selectedText,
                isPrivate: intent.isPrivate == true
            )
            #if AFTERWORD_OWNER_BUILD
            self.noteTraining(intent.keepsForTraining, jobID: jobID)
            #endif
        }
    }

    // MARK: - Warm session

    /// Opens the microphone and keeps it warm (`WarmDictationPolicy.keptWarm`). Checks the speech
    /// engine and the microphone permission first; neither problem ever opens the microphone.
    @discardableResult
    func startWarmSession(jobID: String? = nil) async -> Bool {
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
        extendExpiry()
        startHeartbeat()
        publishSnapshot(signal: true)
        return true
    }

    /// Ends the warm session; a dictation under way is cancelled.
    func stopWarmSession(reason: String, deactivateAudioSession: Bool = true) {
        guard engine != nil || state != .offline || activeJob != nil else { return }
        // When yielding the AVAudioSession to library recording/playback (`deactivateAudioSession == false`),
        // never queue an async alert-preference reset that could race the incoming owner's configuration.
        cancelActiveJob()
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

    private func extendExpiry() {
        expiresAt = Date().addingTimeInterval(WarmDictationPolicy.keptWarm)
        scheduleExpiry(after: WarmDictationPolicy.keptWarm)
    }

    private func scheduleExpiry(after interval: TimeInterval) {
        expiryTimer?.invalidate()
        expiryTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.state == .recording || self.state == .transcribing || self.state == .starting {
                    // Never cut a dictation off here; the recording cap (`enforceRecordingCap`)
                    // bounds it. Check again shortly.
                    self.scheduleExpiry(after: 5)
                } else {
                    self.stopWarmSession(reason: "unused for 15 minutes")
                }
            }
        }
    }

    private func openEngine() async throws {
        let openGen = audioSessionGeneration.bump()
        try await Self.activateAudioSession(
            expectedGeneration: openGen,
            generation: audioSessionGeneration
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
            logWarmRouteDiagnostics(tapFormat: format)
        } catch {
            // The session went active above; give it back unless Afterword's own recording or
            // playback holds it.
            deactivateAudioSessionIfUnused()
            throw error
        }
        observeAudioSession()
    }

    private nonisolated static func activateAudioSession(
        expectedGeneration: UInt64,
        generation: AudioSessionGeneration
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
                    try configureWarmInput(session, opening: true)
                    guard generation.current() == expectedGeneration else {
                        continuation.resume(throwing: CocoaError(.userCancelled))
                        return
                    }
                    try session.setActive(true)
                    if generation.current() == expectedGeneration { preferWarmHeadset(session) }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// The app owns this native route and can request full-bandwidth Bluetooth.
    /// A failure of WebKit's call link says nothing about this different signal path.
    private nonisolated static func configureWarmInput(_ session: AVAudioSession, opening: Bool = false) throws {
        let headset = KeyboardMicrophoneSetting.connectedHeadset != nil
        guard opening || session.categoryOptions.contains(.allowBluetoothHFP) != headset else { return }
        if headset {
            try KeyboardMicrophoneSetting.configureBluetooth(session)
        } else {
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        }
    }

    /// Pick the connected headset before installing the tap, never while speaking.
    private nonisolated static func preferWarmHeadset(_ session: AVAudioSession) {
        KeyboardMicrophoneSetting.preferHeadsetInput(session)
    }

    /// Reconcile an already open mic after a headset change, between jobs.
    private func refreshWarmInput() {
        guard engine != nil else { return }
        let generation = audioSessionGeneration
        let expected = generation.current()
        let log = log
        Self.audioSessionQueue.async {
            guard generation.current() == expected else { return }
            do {
                let session = AVAudioSession.sharedInstance()
                try Self.configureWarmInput(session)
                if generation.current() == expected { Self.preferWarmHeadset(session) }
            } catch {
                log.warning("Keyboard warm microphone route change failed (\(error.localizedDescription))")
            }
        }
    }

    private func logWarmRouteDiagnostics(tapFormat: AVAudioFormat?) {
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
            btHighQualityEnabled: hqEnabled
        )
        log.info(diag.logLine)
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
                logWarmRouteDiagnostics(tapFormat: format)
                refreshWarmInput()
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
            if engine != nil {
                guard await speechModelReady(jobID: command.jobID) else { return }
            } else {
                guard await startWarmSession(jobID: command.jobID) else { return }
            }
            begin(
                jobID: command.jobID, style: command.style, document: command.document, blocksCleanup: command.blocksCleanup,
                textBefore: command.textBefore, textAfter: command.textAfter, selectedText: command.selectedText,
                isPrivate: command.isPrivate == true
            )
            #if AFTERWORD_OWNER_BUILD
            noteTraining(command.keepsForTraining, jobID: command.jobID)
            #endif
        case .stop:
            guard activeJob?.id == command.jobID else { return }
            #if AFTERWORD_OWNER_BUILD
            // Its tray was tapped while it recorded.
            if command.keepsForTraining == false { noteTraining(false, jobID: command.jobID) }
            #endif
            finish(stopSentAt: command.sentAt)
        case .cancel:
            guard activeJob?.id == command.jobID, state == .recording || state == .transcribing else { return }
            cancelActiveJob()
            state = engine != nil ? .ready : .offline
            publishSnapshot(signal: true)
        }
    }

    #if AFTERWORD_OWNER_BUILD
    /// Whether the dictation under way may be kept for training, saved with its recording for a later
    /// keyboard's retry.
    private func noteTraining(_ keeps: Bool?, jobID: String) {
        guard activeJob?.id == jobID, state == .recording, activeJob?.record.keepsForTraining != keeps,
              activeJob?.record.isPrivate != true else { return }
        activeJob?.record.keepsForTraining = keeps
        if let record = activeJob?.record { recovery.begin(record) }
    }
    #endif

    private func begin(
        jobID: String, style: DictationStyle, document: UUID?, blocksCleanup: Bool, textBefore: String?, textAfter: String?,
        selectedText: String? = nil, isPrivate: Bool
    ) {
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
        // Private for good from here: every later step reads `record.isPrivate`.
        let isPrivate = isPrivate || bridge?.isPrivateField() == true
        let preferences = preferences(isPrivate: isPrivate)
        let url = recovery.makeAudioURL()
        let session = AVAudioSession.sharedInstance()
        let input = session.currentRoute.inputs.first
        let onHeadset = input?.portType == .bluetoothHFP || input?.portType == .bluetoothLE
        #if AFTERWORD_OWNER_BUILD
        let hub = PhoneTrainingCapture.store?.hubEndpoint()
        // Never for Verbatim: the hub's model always cleans up as it transcribes. The field rule is cleanup's, as in
        // the keyboard. Set before the first sample.
        let mayStream = preferences.automaticEngine && style != .verbatim && !blocksCleanup && MicCalibrationSession.current() == nil
        hubStream = mayStream ? hub.map { HubStreamingSession(endpoint: $0) } : nil
        writer.hubStream = hubStream
        #endif
        guard writer.begin(url: url, format: engine.inputNode.outputFormat(forBus: 0), onHeadset: onHeadset) else {
            fail("Couldn't record the dictation", jobID: jobID)
            return
        }
        let micName = AudioRouteDiagnostics.sanitize(input?.portName) ?? activeMicrophoneName
        activeMicrophoneName = micName
        // Saved as it starts: one iOS ends Afterword in the middle of is found at the next launch.
        let editSelection = blocksCleanup || isPrivate ? nil : selectedText
        let isEdit = editSelection?.contains(where: { !$0.isWhitespace }) == true
        let record = KeyboardPendingRecording(
            id: jobID, fileName: url.lastPathComponent, place: .appGroup, document: document,
            style: style, blocksCleanup: blocksCleanup, isEdit: isEdit, isPrivate: isPrivate, seconds: 0, attempts: 0,
            reported: true
        )
        recovery.begin(record)
        activeJob = (
            jobID, style, document, blocksCleanup, micName, preferences.warmEngine, preferences.parakeetVariant, record,
            isPrivate ? nil : textBefore, isPrivate ? nil : textAfter, editSelection
        )
        recordingStartedAt = Date()
        let fromTapMs = startCommandAt.map { Int((Date().timeIntervalSince($0) * 1_000).rounded()) }
        startCommandAt = nil
        // The warm microphone is already running: recording starts as the command lands (CBT-78).
        log.info("start: warm fromTap=\(fromTapMs.map { "\($0)ms" } ?? "?") device=\(micName ?? "?") input=\(input?.portType.rawValue ?? "?") hq=\(self.lastHQBluetooth == true)")
        calibrationJob = isPrivate ? nil : MicCalibrationSession.current().map { session in (jobID, session, fromTapMs) }
        state = .recording
        // Fast Local loads while the user speaks (a no-op once loaded, or on another tier).
        if !blocksCleanup { PhoneDictationCleanup.prepareLocalTaggerIfSelected() }
        #if AFTERWORD_OWNER_BUILD
        if hubStream != nil { HubTranscriptionClient.shared.warmUp(endpoint: hub) }
        if !isPrivate { HubContextClient.shared.refresh(endpoint: hub) }
        #endif
        lastMessage = nil
        extendExpiry()
        publishSnapshot(signal: true)
    }

    /// Stops at the recording cap: transcribes what was said, or discards silence.
    private func enforceRecordingCap() {
        guard state == .recording, let recordingStartedAt, let job = activeJob else { return }
        let elapsed = Date().timeIntervalSince(recordingStartedAt)
        switch WarmDictationPolicy.capAction(
            elapsed: elapsed,
            loudestPeak: writer.loudestPeak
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
        }
    }

    private func finish(stopSentAt: TimeInterval? = nil) {
        guard let job = activeJob, state == .recording else { return }
        let stoppedAt = ContinuousClock.now
        #if AFTERWORD_OWNER_BUILD
        let startedAt = recordingStartedAt ?? Date()
        let stopDate = stopSentAt.map(Date.init(timeIntervalSince1970:)) ?? Date()
        let hubStream = hubStream
        self.hubStream = nil
        #endif
        let captured = writer.end()
        state = .transcribing
        if captured?.headsetGap == true {
            log.warning("Keyboard warm session had a gap in Bluetooth input")
        }
        recordingStartedAt = nil
        publishSnapshot(signal: true)
        let preferences = preferences(isPrivate: job.record.isPrivate)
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
        guard let captured, captured.duration >= WarmDictationPolicy.minimumDuration,
              !WarmDictationPolicy.isSilent(loudestPeak: captured.loudestPeak) else {
            #if AFTERWORD_OWNER_BUILD
            hubStream?.abort()
            #endif
            calibrationResult?.save()
            recovery.finish(job.record, as: .cancelled)
            activeJob = nil
            recordWarmTelemetry(
                engine: job.engine,
                parakeetVariant: job.parakeetVariant,
                microphoneName: job.microphoneName,
                audioSeconds: captured?.duration ?? 0,
                stopToFieldMs: nil,
                result: captured?.hadWriteErrors == true ? .failed : .nothingHeard
            )
            fail(captured?.hadWriteErrors == true ? "Couldn't record the dictation" : "No speech heard", jobID: job.id)
            return
        }
        // Saved before anything else: if it can't be transcribed here, or the app is ended first,
        // it's tried again. Its WAV stays here until then.
        var record = job.record
        record.seconds = captured.duration
        record.recordedAt = Date().timeIntervalSince1970
        let recovery = recovery
        recovery.begin(record)
        // Finish and deliver even when the app goes to the background mid-transcription.
        let backgroundTask = WarmDictationBackgroundTask()
        transcription = Task { [weak self, record] in
            // Until it's delivered or kept, this only returns early because it was cancelled.
            var ending = WarmDictationRecovery.Ending.cancelled
            defer {
                recovery.finish(record, as: ending)
                backgroundTask.end()
            }
            guard let self else { return }
            let bridge = self.bridge
            let originalSelection = job.blocksCleanup ? nil : job.selectedText
            let isEditMode = originalSelection?.contains(where: { !$0.isWhitespace }) == true
            let background = Task.detached(priority: .userInitiated) {
                var loaded = KeyboardCleanupBackground.load(
                    textBefore: job.textBefore, textAfter: job.textAfter, isPrivate: job.record.isPrivate, bridge: bridge
                )
                if isEditMode, let originalSelection {
                    loaded.selectedText = originalSelection
                }
                return loaded
            }
            #if AFTERWORD_OWNER_BUILD
            let recognitionStarted = ContinuousClock.now
            let localASRMs = OSAllocatedUnfairLock(initialState: 0)
            #endif
            let transcribeHere = { @MainActor @Sendable in
                let result = await self.transcribe(
                    captured.url, engine: job.engine, parakeetVariant: job.parakeetVariant,
                    verbatim: job.style == .verbatim, hints: preferences.vocabulary.recognitionHints
                )
                #if AFTERWORD_OWNER_BUILD
                localASRMs.withLock { $0 = recognitionStarted.duration(to: .now).milliseconds }
                #endif
                return result
            }
            #if AFTERWORD_OWNER_BUILD
            let (outcome, hub) = await self.race(
                hubStream, audioSeconds: captured.duration, style: job.style, background: background, preferences: preferences,
                local: transcribeHere
            )
            #else
            let outcome = await transcribeHere()
            #endif
            // Still this session's job (not cancelled, nor replaced) at every step until it's
            // published; until then it stays the active job, so nothing starts beside it.
            guard !Task.isCancelled, self.activeJob?.id == job.id else { return }
            var formatted: String?
            var cleanedUp: PhoneDictationCleanup.Cleaned?
            #if AFTERWORD_OWNER_BUILD
            var training: TrainingDictationRecord?
            var diagnosticContext = RecentDictationDiagnostic.Context()
            var hubTriedCloud = false
            #else
            let hubTriedCloud = false
            #endif
            var editRewriteFailed = false
            if case .success(let raw) = outcome {
                #if AFTERWORD_OWNER_BUILD
                let tier = preferences.effectiveHostCleanupTier
                let deviceHasKey = hub.cleanup?.isPaused == true
                    && ProviderKeyStore.hasKey(for: preferences.hostCloudModel, isAutomatic: tier == .automatic)
                hubTriedCloud = !isEditMode && hub.cleanup?.triedCloud(deviceHasKey: deviceHasKey) == true
                let prepared = isEditMode ? nil : hub.cleanup?.prepared(for: tier, deviceHasKey: deviceHasKey)
                #else
                let prepared: DictationPipeline.Prepared? = nil
                #endif
                #if AFTERWORD_OWNER_BUILD
                let hubFormatted = (!isEditMode ? hub.cleanup?.formattedText : nil).flatMap { $0.isEmpty ? nil : $0 }
                #else
                let hubFormatted: String? = nil
                #endif
                if let prepared {
                    formatted = prepared.formattedText
                } else if let hubFormatted {
                    formatted = hubFormatted
                } else {
                    formatted = await Self.format(raw, style: job.style, preferences: preferences)
                }
                guard !Task.isCancelled, self.activeJob?.id == job.id else { return }
                #if AFTERWORD_OWNER_BUILD
                var record = TrainingDictationRecord(capturedAt: startedAt.timeIntervalSince1970, source: .iosWarmSession, rawText: raw)
                record.selectedEngine = job.engine.rawValue
                record.actualEngine = hub.won ? HubTranscriptionClient.hubCohere2BEngineID : job.engine.rawValue
                record.hubReadyMs = hub.ms
                // A write that failed left a gap in the clip: it's still transcribed, marked incomplete.
                if captured.hadWriteErrors { record.captureComplete = false }
                record.style = job.style.rawValue
                record.audioSeconds = captured.duration
                record.formattedText = formatted
                record.cleanupTier = preferences.effectiveHostCleanupTier.rawValue
                record.appBuild = TrainingDictationRecord.currentAppBuild
                training = record
                #endif
                // Text-only cleanup in the host app. If all available stages fail, keep the
                // formatter's text (or leave the selection unchanged in Edit Mode).
                // Never in a field that keeps dictation as heard (`KeyboardFieldPolicy.blocksTextCleanup`).
                if let text = formatted, !text.isEmpty, (isEditMode || preferences.effectiveHostCleanupTier != .rulesOnly), !job.blocksCleanup {
                    var ran: PhoneDictationCleanup.Cleaned
                    if let prepared {
                        ran = PhoneDictationCleanup.Cleaned(result: prepared.cleaned)
                    } else {
                        let inputs = await background.value
                        ran = await PhoneDictationCleanup.clean(
                            text, style: job.style, background: inputs, preferences: preferences,
                            skipsCloud: hubTriedCloud, log: self.log
                        )
                        #if AFTERWORD_OWNER_BUILD
                        if ran.result.outcome != .skipped, ran.engine != "fast-local" || ran.usedLocalFallback {
                            diagnosticContext = .init(
                                inputs.request(text: "", style: job.style, vocabulary: preferences.vocabulary),
                                includesSurroundingContext: preferences.hostSendsSurroundingContext
                            )
                            if ran.engine == "apple-fm" {
                                diagnosticContext = .init(surrounding: diagnosticContext.surrounding)
                            }
                        }
                        #endif
                    }
                    #if AFTERWORD_OWNER_BUILD
                    // The provider that refused the hub, even when Fast Local then cleaned up here: the strip says so.
                    if !isEditMode, let cleanup = hub.cleanup, prepared != nil || hubTriedCloud {
                        ran.engine = ran.engine ?? cleanup.engine
                        ran.provider = cleanup.provider
                        ran.httpStatus = cleanup.httpStatus
                        ran.failure = cleanup.failure
                    }
                    #endif
                    cleanedUp = ran
                    let cleaned = ran.result
                    guard !Task.isCancelled, self.activeJob?.id == job.id else { return }
                    if isEditMode, let originalSelection {
                        if cleaned.outcome == .applied {
                            let replacement = DictationEditMode.preserveWhitespace(
                                rewritten: cleaned.text,
                                matching: originalSelection,
                                flattenNewlines: false
                            )
                            if replacement.isEmpty {
                                editRewriteFailed = true
                            } else {
                                formatted = replacement
                            }
                        } else {
                            editRewriteFailed = true
                        }
                    } else {
                        formatted = cleaned.text
                    }
                    self.log.info("Keyboard dictation cleanup (\(preferences.effectiveHostCleanupTier.rawValue)): \(cleaned.outcome.rawValue) in \(cleaned.milliseconds) ms")
                    #if AFTERWORD_OWNER_BUILD
                    training?.cleanedText = formatted
                    training?.cleanupStatus = cleaned.outcome.rawValue
                    training?.cleanupMs = cleaned.milliseconds
                    training?.cleanupReason = cleaned.reason
                    training?.cleanupRejectedText = cleaned.rejectedText
                    training?.cleanupEngine = ran.engine
                    training?.cleanupHTTPStatus = ran.httpStatus
                    training?.cleanupProvider = ran.provider?.rawValue
                    #endif
                } else if isEditMode, let text = formatted, !text.isEmpty {
                    editRewriteFailed = true
                }
            }
            self.transcription = nil
            self.activeJob = nil
            let stopToFieldMs = stoppedAt.duration(to: .now).milliseconds
            switch outcome {
            case .success:
                if editRewriteFailed {
                    ending = .delivered
                    self.fail(
                        KeyboardCleanupNotice.editFailed(cleanedUp?.failure) ?? "Rewrite failed, selection unchanged", jobID: job.id
                    )
                    break
                }
                guard let text = formatted, !text.isEmpty else {
                    ending = .delivered
                    calibrationResult?.save()
                    self.recordWarmTelemetry(
                        engine: job.engine,
                        parakeetVariant: job.parakeetVariant,
                        microphoneName: job.microphoneName,
                        audioSeconds: captured.duration,
                        stopToFieldMs: nil,
                        result: .nothingHeard,
                        captureIncomplete: captured.hadWriteErrors
                    )
                    self.fail("No speech heard", jobID: job.id)
                    break
                }
                var heard = calibrationResult
                heard?.text = text
                let cleanupNotice = cleanedUp.flatMap { ran in
                    KeyboardCleanupNotice.notice(
                        engine: ran.engine,
                        status: ran.result.outcome.rawValue,
                        failure: ran.failure,
                        httpStatus: ran.httpStatus,
                        defaults: KeyboardKitStorage.defaults
                    )
                }
                var baseResult = KeyboardResult(
                    jobID: job.id,
                    text: text,
                    style: job.style,
                    document: job.document,
                    cleanupNoticeTitle: cleanupNotice?.title,
                    cleanupNoticeDetail: cleanupNotice?.detail,
                    replacedSelection: isEditMode ? originalSelection : nil
                )
                if record.isPrivate { (baseResult.isPrivate, baseResult.recordedAt) = (true, record.recordedAt) }
                #if AFTERWORD_OWNER_BUILD
                var result = baseResult
                result.hubDictation = hub.dictation
                if !record.isPrivate, let winner = RecentDictationDiagnostic.Winner(
                    engine: hub.won ? HubTranscriptionClient.hubCohere2BEngineID : job.engine.rawValue,
                    streamed: hub.won
                ) {
                    let cleanup = cleanedUp?.result
                    let model = cleanedUp?.engine
                    let usedFastLocal = model == "fast-local"
                    let usedLocal = usedFastLocal || model == "apple-fm" // an edit's fallback
                    let fellBack = usedLocal && (hubTriedCloud || cleanedUp?.usedLocalFallback == true)
                    let provider = usedFastLocal ? "local" : model == "apple-fm" ? "apple"
                        : model.flatMap(CloudTextModel.init(rawValue:))?.provider.rawValue ?? cleanedUp?.provider?.rawValue
                    let hubContext = hubTriedCloud || hub.cleanup?.finalText != nil ? hub.cleanup?.context : nil
                    result.recentDictationDiagnostic = .init(
                        timestamp: stopDate,
                        winner: winner,
                        audioSeconds: captured.duration,
                        stopTailBytes: hubStream?.stopTailBytes,
                        asrMs: hub.asrMs ?? localASRMs.withLock { $0 },
                        cleanup: .init(
                            provider: provider,
                            model: model,
                            outcome: cleanup?.outcome,
                            reason: cleanup?.reason,
                            httpStatus: cleanedUp?.httpStatus,
                            milliseconds: (cleanup?.milliseconds ?? 0) + (fellBack ? hub.cleanup?.ms ?? 0 : 0),
                            localFallback: fellBack,
                            cloudFailure: cleanedUp?.failure
                        ),
                        context: hubContext ?? diagnosticContext
                    )
                }
                #else
                let result = baseResult
                #endif
                let publishedResult = result
                ending = recovery.deliver(text, of: record) {
                    let publish = { self.bridge?.publishResult(publishedResult) == true }
                    #if AFTERWORD_OWNER_BUILD
                    // Training Capture: the clip waits (moved, not deleted) for the keyboard to say where the
                    // text went; only from a field capture allows, with its tray untapped.
                    if record.keepsForTraining == true, var record = training {
                        record.totalMs = stopToFieldMs
                        record.calibration = calibration?.session.trainingTag(heard)
                        return PhoneTrainingCapture.stageWarm(record, audio: captured.url, jobID: job.id, once: publish)
                    }
                    #endif
                    return publish()
                }
                heard?.save()
                guard ending == .delivered else {
                    self.log.error("Keyboard dictation's text couldn't be given to the keyboard")
                    self.recordWarmTelemetry(
                        engine: job.engine,
                        parakeetVariant: job.parakeetVariant,
                        microphoneName: job.microphoneName,
                        audioSeconds: captured.duration,
                        stopToFieldMs: nil,
                        result: ending == .notSaved ? .failed : .kept,
                        captureIncomplete: captured.hadWriteErrors
                    )
                    self.fail(
                        // The bridge takes no private text once the section is closed.
                        self.bridge?.mayPass(isPrivate: record.isPrivate, recordedAt: record.recordedAt) == false
                            ? "Private is locked. Kept to try again" : "Couldn't reach the keyboard. Copy the text in Afterword",
                        jobID: job.id
                    )
                    break
                }
                #if AFTERWORD_OWNER_BUILD
                // By then the keyboard has kept (or dropped) the clip: what changed goes to the hub.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(10))
                    PhoneTrainingCapture.send()
                }
                #endif
                #if AFTERWORD_OWNER_BUILD
                let heardByHub = hub.won
                #else
                let heardByHub = false
                #endif
                self.recordWarmTelemetry(
                    engine: job.engine,
                    parakeetVariant: job.parakeetVariant,
                    heardByHub: heardByHub,
                    microphoneName: job.microphoneName,
                    audioSeconds: captured.duration,
                    stopToFieldMs: stopToFieldMs,
                    result: .held,
                    captureIncomplete: captured.hadWriteErrors,
                    cleanedUp: cleanedUp
                )
                self.state = self.engine != nil ? .ready : .offline
                // Names the finished job, so the keyboard ties the result to its own dictation.
                self.publishSnapshot(signal: true, jobID: job.id)
            case .failure(let message):
                calibrationResult?.save()
                if isEditMode {
                    ending = .cancelled
                    self.recordWarmTelemetry(
                        engine: job.engine,
                        parakeetVariant: job.parakeetVariant,
                        microphoneName: job.microphoneName,
                        audioSeconds: captured.duration,
                        stopToFieldMs: nil,
                        result: .failed,
                        captureIncomplete: captured.hadWriteErrors
                    )
                    self.fail(message, jobID: job.id)
                    break
                }
                // What was said is kept: the keyboard has it before it hears about the failure.
                ending = recovery.keep(record, problem: message)
                let report: String
                switch ending {
                case .handedOver:
                    self.log.info("Keyboard dictation handed to the keyboard to try again (\(message))")
                    report = "Couldn't transcribe yet. Kept to try again"
                case .keptHere:
                    self.log.warning("Keyboard dictation kept in Afterword to try again (\(message))")
                    report = "Couldn't transcribe. Open Afterword to try again"
                default:  // Not saved.
                    self.log.error("Keyboard dictation couldn't be saved to try again (\(message))")
                    report = "Couldn't save it. Try again in Afterword now"
                }
                self.recordWarmTelemetry(
                    engine: job.engine,
                    parakeetVariant: job.parakeetVariant,
                    microphoneName: job.microphoneName,
                    audioSeconds: captured.duration,
                    stopToFieldMs: nil,
                    result: ending == .notSaved ? .failed : .kept,
                    captureIncomplete: captured.hadWriteErrors
                )
                self.fail(report, jobID: job.id)
            }
            if self.closesAfterTranscription {
                self.closesAfterTranscription = false
                self.closeSession()
                if self.state != .failed { self.state = .offline }
                self.publishSnapshot(signal: true, jobID: job.id)
            }
        }
    }

    /// The kept dictation's Try Again (`WarmDictationRecovery.kept`): with the engine chosen now, in
    /// its own style, and without cleanup, like the keyboard's own retries.
    func tryAgain(_ kept: WarmDictationRecovery.Kept) {
        let preferences = preferences(isPrivate: kept.record.isPrivate)
        Task {
            await recovery.retry(kept.record.id) { url, record in
                let heard = await self.transcribe(
                    url, engine: preferences.warmEngine, parakeetVariant: preferences.parakeetVariant,
                    verbatim: record.style == .verbatim, hints: preferences.vocabulary.recognitionHints
                )
                guard case .success(let raw) = heard else { return heard }
                return .success(await Self.format(raw, style: record.style, preferences: preferences))
            }
        }
    }

    /// Pure string work, off the main actor.
    private static func format(_ raw: String, style: DictationStyle, preferences: KeyboardPreferences) async -> String {
        await Task.detached(priority: .userInitiated) {
            DictationFormatter.format(
                raw,
                style: style,
                vocabulary: preferences.vocabulary,
                options: preferences.formatting,
                isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
            )
        }.value
    }

    private func recordWarmTelemetry(
        engine: WarmSessionEngine,
        parakeetVariant: String,
        heardByHub: Bool = false,
        microphoneName: String?,
        audioSeconds: Double,
        stopToFieldMs: Int?,
        result: KeyboardLastDictation.Result,
        captureIncomplete: Bool = false,
        cleanedUp: PhoneDictationCleanup.Cleaned? = nil
    ) {
        var engineID: String
        var engineLabel: String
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
        #if AFTERWORD_OWNER_BUILD
        if heardByHub { (engineID, engineLabel) = (HubTranscriptionClient.hubCohere2BEngineID, "Cohere 2B (Hub)") }
        #endif
        var entry = KeyboardLastDictation(
            engineID: engineID,
            engineLabel: engineLabel,
            stopToFieldMs: stopToFieldMs,
            audioSeconds: audioSeconds,
            result: result,
            microphoneName: microphoneName,
            cleanupEngine: cleanedUp?.engine,
            cleanupStatus: cleanedUp?.result.outcome.rawValue,
            cleanupReason: cleanedUp?.result.reason,
            cloudFailure: cleanedUp?.failure
        )
        // A write that failed (numbers only, never text): Settings says "audio incomplete".
        if captureIncomplete { entry.captureIncomplete = true }
        KeyboardLastDictationTelemetry.record(entry, bridge: bridge)
    }

    private func cancelActiveJob() {
        transcription?.cancel()
        transcription = nil
        _ = writer.end()
        #if AFTERWORD_OWNER_BUILD
        hubStream?.abort()
        hubStream = nil
        #endif
        if let activeJob { recovery.finish(activeJob.record, as: .cancelled) }
        activeJob = nil
        recordingStartedAt = nil
    }

    #if AFTERWORD_OWNER_BUILD
    /// The hub's part in one dictation.
    private struct HubAnswer {
        /// The text is the hub's.
        var won = false
        var ms: Int?
        var asrMs: Int?
        /// What the hub made of its text, when that text won.
        var cleanup: HubPipelinedCleanup?
        var dictation: HubHeardDictation?
    }

    private struct LocalFailure: Error {
        let message: String
    }

    /// Treated as a local failure during the race so an empty local transcript never cancels a hub
    /// request still transcribing/cleaning real speech before the rescue deadline.
    private struct EmptyLocalTranscript: Error {}

    /// The dictation's text from this iPhone's model (`local`), raced by the hub's better one. The hub already has the
    /// audio, and cleans its text up too when it can.
    private func race(
        _ stream: HubStreamingSession?, audioSeconds: Double, style: DictationStyle,
        background: Task<KeyboardCleanupBackground, Never>, preferences: KeyboardPreferences,
        local: @escaping @MainActor @Sendable () async -> WarmDictationRecovery.Transcription
    ) async -> (WarmDictationRecovery.Transcription, HubAnswer) {
        guard let stream else { return (await local(), HubAnswer()) }
        let deadline = KeyboardCleanupBackground.hubDeadline(audioSeconds: audioSeconds, preferences: preferences)
        do {
            let raced = try await HubTranscriptionRacer.race(
                // A hub that isn't answering isn't waited for.
                hubDeadline: HubTranscriptionClient.isAnswering(stream.endpoint) ? deadline : .zero,
                hub: {
                    await stream.finish(metadata: background.value.hubMetadata(
                        style: style, preferences: preferences, deadline: deadline
                    ))
                },
                local: {
                    switch await local() {
                    case .success(let text):
                        try HubTranscriptionRacer.requireSpeech(in: text, orThrow: EmptyLocalTranscript())
                        return text
                    case .failure(let message): throw LocalFailure(message: message)
                    }
                }
            )
            switch raced {
            case .hub(let text, _, let asrMs, let totalMs, let cleanup):
                log.info("Keyboard dictation heard by the hub: asr=\(asrMs)ms total=\(totalMs)ms")
                return (.success(text), HubAnswer(
                    won: true, ms: totalMs, asrMs: asrMs, cleanup: cleanup,
                    dictation: HubHeardDictation(id: stream.streamID, raw: text, cleanup: cleanup)
                ))
            case .local(let text, let hub):
                log.info("Keyboard dictation not heard by the hub: \(hub.missReason?.rawValue ?? "miss") \(hub.totalMs)ms")
                // It may have answered too late, and kept its own text.
                return (.success(text), HubAnswer(ms: hub.totalMs, dictation: HubHeardDictation(id: stream.streamID)))
            }
        } catch is EmptyLocalTranscript {
            return (.success(""), HubAnswer())
        } catch {
            return (.failure((error as? LocalFailure)?.message ?? "Couldn't transcribe"), HubAnswer())
        }
    }
    #endif

    private func transcribe(
        _ url: URL, engine: WarmSessionEngine, parakeetVariant: String, verbatim: Bool, hints: [String]
    ) async -> WarmDictationRecovery.Transcription {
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
                return .success(try await transcribeWithCohereNano(url, verbatim))
            }
        } catch let error as TranscriptionCoordinator.WarmDictationError {
            return .failure(error.localizedDescription)
        } catch {
            log.warning("Keyboard dictation transcription failed: \(error.localizedDescription)")
            return .failure("Couldn't transcribe")
        }
    }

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
            audioLevel: state == .recording ? writer.takePeak() : 0,
            jobID: jobID ?? activeJob?.id,
            message: state == .failed ? lastMessage : nil,
            messageAt: state == .failed ? messageAt : nil
        )
        bridge.writeSnapshot(snapshot)
        if signal { KeyboardBridgeSignal.snapshot.post() }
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
        let headsetGap: Bool
    }

    private let lock = NSLock()
    private var file: AVAudioFile?
    private var url: URL?
    private var frames: AVAudioFramePosition = 0
    private var writeErrors = 0
    private var sampleRate: Double = 0
    private var peak: Float = 0
    private var loudest: Float = 0
    private var onHeadset = false
    private var dropout = KeyboardHeadsetDropout()
    #if AFTERWORD_OWNER_BUILD
    /// Gets a copy of every sample from the next `begin` until `end`.
    var hubStream: HubStreamingSession? {
        get { lock.withLock { stream } }
        set { lock.withLock { stream = newValue } }
    }
    private var stream: HubStreamingSession?
    #endif

    /// Installs the input tap from a nonisolated context, so Swift 6 never inherits
    /// `@MainActor` isolation into the real-time callback (which traps with
    /// `swift_task_reportUnexpectedExecutor`). Mirrors `AudioCaptureWriter.installTap(on:)`.
    nonisolated func installTap(on input: AVAudioInputNode, format: AVAudioFormat) {
        input.installTap(onBus: 0, bufferSize: 2_048, format: format) { [weak self] buffer, _ in
            self?.append(buffer)
        }
    }

    func begin(url: URL, format: AVAudioFormat, onHeadset: Bool) -> Bool {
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
        self.onHeadset = onHeadset
        dropout = KeyboardHeadsetDropout()
        frames = 0
        writeErrors = 0
        sampleRate = format.sampleRate
        peak = 0
        loudest = 0
        lock.unlock()
        return true
    }

    nonisolated func append(_ buffer: AVAudioPCMBuffer) {
        #if AFTERWORD_OWNER_BUILD
        var activeStream: HubStreamingSession?
        var streamRate: Double = 0
        #endif
        lock.lock()
        guard let file else {
            lock.unlock()
            return
        }
        do {
            try file.write(from: buffer)
            // Only audio that reached the file counts toward the dictation's length.
            frames += AVAudioFramePosition(buffer.frameLength)
        } catch {
            writeErrors += 1
            lock.unlock()
            return
        }
        if let channels = buffer.floatChannelData {
            let channelCount = max(1, Int(buffer.format.channelCount))
            let frameCount = Int(buffer.frameLength)
            if onHeadset {
                dropout.observe(UnsafeBufferPointer(start: channels[0], count: frameCount), sampleRate: sampleRate)
            }
            var bufferPeak: Float = 0
            for ch in 0..<channelCount {
                let samples = channels[ch]
                for index in 0..<frameCount {
                    bufferPeak = max(bufferPeak, abs(samples[index]))
                }
            }
            peak = max(peak, bufferPeak)
            loudest = max(loudest, bufferPeak)
            #if AFTERWORD_OWNER_BUILD
            if let stream, stream.isAcceptingAudio {
                activeStream = stream
                streamRate = sampleRate
            }
            #endif
        }
        lock.unlock()
        #if AFTERWORD_OWNER_BUILD
        if let activeStream, let channels = buffer.floatChannelData {
            let channelCount = max(1, Int(buffer.format.channelCount))
            let frameCount = Int(buffer.frameLength)
            let samples = channelCount == 1 ? Array(UnsafeBufferPointer(start: channels[0], count: frameCount))
                : (0..<frameCount).map { index in (0..<channelCount).reduce(0) { $0 + channels[$1][index] } / Float(channelCount) }
            activeStream.appendFloat(samples, sampleRate: streamRate)
        }
        #endif
    }

    /// The loudest sample since the last call (0…1).
    func takePeak() -> Float {
        lock.withLock {
            defer { peak = 0 }
            return min(1, peak)
        }
    }

    /// The loudest sample of the dictation under way (0…1).
    var loudestPeak: Float {
        lock.withLock { min(1, loudest) }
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
            loudestPeak: min(1, loudest),
            headsetGap: onHeadset && dropout.detected
        )
        file = nil
        self.url = nil
        frames = 0
        writeErrors = 0
        loudest = 0
        #if AFTERWORD_OWNER_BUILD
        stream = nil
        #endif
        return captured
    }
}

/// Thread-safe monotonic counter so off-main `AVAudioSession` deactivation skips when a newer
/// warm open, library recording, or library playback has already claimed the audio session.
private final class AudioSessionGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func bump() -> UInt64 {
        lock.withLock {
            value &+= 1
            return value
        }
    }

    func current() -> UInt64 {
        lock.withLock { value }
    }
}

// MARK: - Warm-session cleanup (host app only)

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
}

/// Automatic tries text-only cleanup with the selected model, then Fast Local when offline,
/// unkeyed, or the provider rejects the key, is out of quota or is down. Explicit tiers stay
/// pinned even if another provider has a saved key.
///
/// API keys stay strictly in Afterword's shared Keychain access group (never the App Group
/// files, UserDefaults, logs, or CloudKit), so both the warm session and the keyboard extension
/// (when Full Access is enabled) can invoke the user's selected cloud model.
///
/// The formatter's text wins on refusal, deadline or when no model is available.
/// The keyboard supplies the field policy, and the text around the cursor where that policy
/// allows it, because iOS does not identify the host app to third-party keyboards.
enum PhoneDictationCleanup {
    /// Loads Fast Local's model ahead of a dictation when it's the tier (a no-op once loaded).
    static func prepareLocalTaggerIfSelected() {
        let selected = KeyboardBridge.shared()?.preferences.effectiveHostCleanupTier ?? .automatic
        guard selected == .localTagger || selected == .automatic else { return }
        SharedSpeechModels.cleanupTagger.prepare()
    }

    private static let cloudConfigKey = "AfterwordPhoneDictationCloudCleanup"

    /// The model and what it gets come from the keyboard's preferences, which every device shares
    /// (`DictationCloudSettings`), so the warm session never uses another model than the keyboard.
    static var cloudConfig: DictationCloudCleanupConfig {
        get {
            let shared = (KeyboardBridge.shared()?.preferences ?? .default).cloudSettings
            var config = UserDefaults.standard.data(forKey: cloudConfigKey)
                .flatMap { try? JSONDecoder().decode(DictationCloudCleanupConfig.self, from: $0) } ?? DictationCloudCleanupConfig()
            config.model = shared.cloudModel
            config.useCloudInAutomatic = shared.useCloudInAutomatic
            config.sendSurroundingContext = shared.sendSurroundingContext
            return config
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: cloudConfigKey)
            }
        }
    }

    /// A cleanup's result, the engine that ran it, and the cloud provider asked with the HTTP status it failed
    /// with, and why no cloud model cleaned it up (even when Automatic then used Fast Local).
    struct Cleaned {
        var result: DictationCleanupResult
        var engine: String?
        var provider: DictationCloudProvider?
        var httpStatus: Int?
        var failure: CloudFailure?
        var usedLocalFallback = false
    }

    /// The formatter's text cleaned up by the chosen tier, or as it is when there's no cleanup to run. `skipsCloud`:
    /// Automatic goes straight to Fast Local.
    static func clean(
        _ formatted: String, style: DictationStyle, background: KeyboardCleanupBackground,
        preferences: KeyboardPreferences, skipsCloud: Bool = false, log: AppLog
    ) async -> Cleaned {
        let cleanup = DictationCleanup(
            background.request(text: formatted, style: style, vocabulary: preferences.vocabulary),
            options: preferences.formatting,
            projectSymbols: background.projectSymbols,
            isCommonWord: { KeyboardCommonWordChecker.isCommonEnglishWord($0) }
        )
        if let skipped = cleanup.skipped { return Cleaned(result: skipped) }
        let isEditMode = background.selectedText != nil
        var config = cloudConfig
        // As this dictation may: a private one's differ from the saved ones.
        config.useCloudInAutomatic = preferences.hostUsesCloudInAutomatic
        config.sendSurroundingContext = preferences.hostSendsSurroundingContext
        if isEditMode {
            config.timeoutMs = max(config.effectiveTimeoutMs, 4_000)
        }
        let timeout = Duration.milliseconds(config.effectiveTimeoutMs)
        // What the provider answered, for the training record; Settings warns of a rejected key or an empty
        // account (backed off for 7 days) until a cleanup works again or the key changes.
        let asked = OSAllocatedUnfairLock<(
            model: CloudTextModel?, provider: DictationCloudProvider?, httpStatus: Int?, failure: String?
        )>(initialState: (nil, nil, nil, nil))
        let failures = CloudCleanupFailureStore(defaults: KeyboardKitStorage.defaults)
        let tier = preferences.effectiveHostCleanupTier
        let isAutomatic = tier == .automatic
        let cloud = CloudFailoverCleanupStage(
            config: config, isAutomatic: isAutomatic, extraDeniedBundleIDs: nil,
            apiKeys: { ProviderKeyStore.keys(for: $0) },
            failures: failures,
            warn: { log.warning($0) },
            onModelOutcome: { attempted, outcome in
                asked.withLock { state in
                    switch outcome {
                    case .success:
                        state.model = attempted
                        if state.httpStatus == nil { state.provider = attempted.provider }
                    case .failure(let error):
                        state.failure = CloudTextError.label(for: error)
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
        func cloudCleaned(_ result: DictationCleanupResult, fallbackEngine: String?) -> Cleaned {
            let heard = asked.withLock { $0 }
            let engine = fallbackEngine ?? heard.model?.rawValue ?? config.model.rawValue
            let keys = ProviderKeyStore.allKeys()
            let isCloudText = result.outcome == .applied && (fallbackEngine == nil || !isAutomatic)
            let failure = isCloudText ? nil : CloudCleanupFailover.failure(
                label: result.outcome == .timedOut ? result.reason : heard.failure ?? result.reason,
                primary: config.model, isAutomatic: isAutomatic, failures: failures, apiKeys: { keys[$0] ?? [] }
            )
            return Cleaned(
                result: result,
                engine: engine,
                provider: heard.provider,
                httpStatus: heard.httpStatus,
                failure: failure,
                usedLocalFallback: fallbackEngine == "fast-local" || fallbackEngine == "apple-fm"
            )
        }
        let foundationStage: @Sendable () -> (any DictationCleanupStage)? = { [config] in
            guard AppleFoundationModels.unavailable() == nil else { return nil }
            return FoundationModelsCleanupStage(
                includeSurroundingContext: config.sendSurroundingContext,
                locale: cleanup.options.language.map(Locale.init(identifier:))
            )
        }
        switch tier {
        case .rulesOnly, .localLLM:
            if isEditMode, let stage = foundationStage() {
                let result = await cleanup.run(stage, deadline: max(timeout, .milliseconds(4_000)))
                return Cleaned(result: result, engine: "apple-fm")
            }
        case .localTagger,
             .automatic where skipsCloud || !config.useCloudInAutomatic:
            if isEditMode {
                if let stage = foundationStage() {
                    let result = await cleanup.run(stage, deadline: max(timeout, .milliseconds(4_000)))
                    return Cleaned(result: result, engine: "apple-fm")
                }
            } else if let tagger = fastLocal() {
                return Cleaned(result: await cleanup.run(tagger, deadline: CleanupTaggerStage.deadline), engine: "fast-local")
            }
        case .foundationModels:
            // The on-device model's first token can take a moment after a cold start.
            if let stage = foundationStage() {
                let result = await cleanup.run(stage, deadline: max(timeout, .milliseconds(3_500)))
                return Cleaned(result: result, engine: "apple-fm")
            }
        case .automatic:
            let usedLocalFallback = OSAllocatedUnfairLock(initialState: false)
            let result = await cleanup.run(AutomaticCleanupStage(cloud: cloud, local: {
                let stage = isEditMode ? foundationStage() : fastLocal()
                if stage != nil { usedLocalFallback.withLock { $0 = true } }
                return stage
            }), deadline: timeout)
            let localEngine = isEditMode ? "apple-fm" : "fast-local"
            return cloudCleaned(result, fallbackEngine: usedLocalFallback.withLock { $0 } ? localEngine : nil)
        case .anthropicCloud:
            return cloudCleaned(await cleanup.run(cloud, deadline: timeout), fallbackEngine: config.model.rawValue)
        }
        return Cleaned(result: cleanup.keepingText(.skipped, nil))
    }

    /// Fails open (keeps the formatter's text) until the model is loaded. Nil until it's downloaded.
    @Sendable private static func fastLocal() -> (any DictationCleanupStage)? {
        let tagger = SharedSpeechModels.cleanupTagger
        guard tagger.isInstalled else { return nil }
        tagger.prepare()
        return CleanupTaggerStage(tagger: tagger)
    }

    static func foundationModelsAvailability() -> (available: Bool, label: String) {
        switch AppleFoundationModels.unavailable() {
        case nil: (true, "Ready (On-Device)")
        case .appleIntelligenceOff: (false, "Turn on Apple Intelligence in Settings")
        case .deviceNotEligible: (false, "This iPhone doesn't support Apple Intelligence")
        case .modelNotReady: (false, "Downloading the on-device model…")
        case .requiresNewerSystem: (false, "Requires iOS 26")
        case .unsupportedLocale, .other: (false, "Unavailable on this iPhone")
        }
    }
}
