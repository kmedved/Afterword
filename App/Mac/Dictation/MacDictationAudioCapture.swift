#if os(macOS)
import AfterwordCore
import AVFoundation
import CoreAudio
import Foundation
import os

// CONTRACT (v2.1 Mac push-to-talk). Owner: Audio agent. API is frozen.

/// Receives one dictation's audio as it is captured: 16 kHz mono Float32, already muted-gated.
/// Called on the audio thread; implementations must not block.
protocol MacDictationSampleSink: AnyObject, Sendable {
    func append(_ samples: [Float])
}

/// What a finished capture looked like (the audio itself went to the sink).
struct MacDictationCaptureSummary: Sendable, Equatable {
    /// Audio delivered to the sink (excludes muted time).
    var durationMs: Int
    var peakLevel: Float
    /// Capture stopped at `MacDictationPreferences.maxUtteranceSeconds`.
    var hitLimit: Bool
    /// The input device used ("MacBook Pro Microphone").
    var deviceName: String?

    /// A finish whose begin never started a stream.
    static let none = MacDictationCaptureSummary(durationMs: 0, peakLevel: 0, hitLimit: false, deviceName: nil)
}

/// The push-to-talk microphone: an `AVAudioEngine` whose input tap converts to 16 kHz mono and
/// streams to the current dictation's sink. Dictation audio is never written to disk and never
/// touches `AudioCaptureService` (the crash-safe recordings path).
///
/// - Start-on-press by default: the engine is built and `prepare()`d ahead of time and started in
///   `begin` on a private serial queue (never the main thread). With `keepWarm`, it keeps running
///   between dictations; nothing is kept while idle except a ~200 ms in-memory ring that is
///   continuously overwritten and prepended to the next dictation so its first syllable isn't
///   clipped.
/// - Streams are identified by their `begin`: `finish` ends only streams begun before it was
///   called, `cancel(ifSink:)` only its own sink's (started or still queued), and `endTailNow`
///   cuts a previous dictation's tail when a new press arrives, keeping the engine running for
///   the new `begin` (its first audio arrives through the pre-roll ring, not a cold start).
/// - `shutdown()` fences the hardware: until `prepare()` is called again, nothing (a late
///   cancel or finish, a route change, `setKeepWarm`) builds or starts the engine.
/// - Device policy: a connected USB microphone comes first when the default input isn't one (not
///   in Whisper Mode): it's opened alone through an input-only HAL unit, never the default input,
///   so AirPods set as the system default stay as they are (CBT-80). Otherwise, with
///   `preferBuiltInMicWithBluetooth`, when the default output is Bluetooth and the default input
///   is that headset, it records from the built-in microphone instead so AirPods don't drop to the
///   hands-free profile.
/// - Rebuilds itself on default-device changes, once per burst (CBT-88). On
///   `AVAudioEngineConfigurationChange` it lets the hardware go and builds again when next needed
///   (rebuilding at once can loop); a change mid-capture is reported through `onInterruption`.
///   Engines it lets go of are stopped, reset and kept alive, never freed: CoreAudio can still
///   call into a replaced engine, which crashed Afterword on the Mac Studio (CBT-88).
/// - DEBUG only: with `AFTERWORD_DICTATION_FIXTURE=/path/to/audio` set, `begin` streams that file
///   (16 kHz mono, real-time paced, then silence) instead of the microphone, for automated tests,
///   and the microphone hardware is never prepared or started (not even with Keep Warm).
final class MacDictationAudioCapture: @unchecked Sendable {
    enum CaptureError: LocalizedError, Equatable {
        case microphoneDenied
        case noInputDevice
        case engineFailed(String)
        /// `begin` after `shutdown()` without a new `prepare()`.
        case dictationOff

        var errorDescription: String? {
            switch self {
            case .microphoneDenied: "Allow Afterword to use the microphone in System Settings"
            case .noInputDevice: "No microphone is available"
            case .engineFailed(let reason): "The microphone could not start: \(reason)"
            case .dictationOff: "Dictation is turned off"
            }
        }
    }

    /// ~20×/s with a 0...1 level while capturing (delivered on the main actor).
    var onLevel: (@MainActor @Sendable (Float) -> Void)? {
        get { stream.withLockUnchecked { $0.onLevel } }
        set { stream.withLockUnchecked { $0.onLevel = newValue } }
    }
    /// The input device disappeared or the engine stopped mid-capture (delivered on the main actor).
    var onInterruption: (@MainActor @Sendable (String) -> Void)? {
        get { stream.withLockUnchecked { $0.onInterruption } }
        set { stream.withLockUnchecked { $0.onInterruption = newValue } }
    }
    /// Capture reached `maxUtteranceSeconds` of delivered audio (delivered on the main actor once
    /// per stream).
    var onLimitReached: (@MainActor @Sendable () -> Void)? {
        get { stream.withLockUnchecked { $0.onLimitReached } }
        set { stream.withLockUnchecked { $0.onLimitReached = newValue } }
    }
    /// Active input device changed or was resolved: `(deviceName, isBluetooth)` on the main actor.
    var onDeviceChange: (@MainActor @Sendable (String?, Bool) -> Void)? {
        get { stream.withLockUnchecked { $0.onDeviceChange } }
        set { stream.withLockUnchecked { $0.onDeviceChange = newValue } }
    }

    private let log: AppLog
    /// Every `AVAudioEngine` / CoreAudio call runs here, never on the main thread.
    private let engineQueue = DispatchQueue(label: "com.kmedved.afterword.dictation.capture", qos: .userInteractive)
    /// State shared with the audio thread.
    private let stream = OSAllocatedUnfairLock(uncheckedState: StreamState())

    // Engine state: `engineQueue` only.
    private var engine: (any MacDictationMicInput)?
    /// The USB microphone the last build chose (`pinnedMicrophone()`), opened or not: a device-list
    /// change rebuilds only when this choice changes (engine builds add and remove their own
    /// aggregate devices, so rebuilding on every list change could loop).
    private var pinChoice: AudioDeviceID?
    private var engineDeviceName: String?
    private var engineDeviceID: AudioDeviceID?
    private var engineTapFormat: AVAudioFormat?
    private var needsRebuild = false
    private var keepWarm = false
    private var preferBuiltInMicWithBluetooth = true
    private var whisperMode = false
    /// The `StreamState.shutdownGeneration` the last `prepare()` saw. The hardware may be used
    /// only while they match: `shutdown()` bumps the generation synchronously, so even work already
    /// queued when Dictation was turned off (a late cancel or finish, a route change) can't build
    /// or start the engine; only a later `prepare()` re-arms it.
    private var armedGeneration = 0
    private var tapBufferLogged = false
    private var listenersInstalled = false
    private var configurationObserver: NSObjectProtocol?
    private var deviceListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    /// Engines this capture let go of, kept alive (stopped and reset, so they hold no hardware)
    /// instead of freed. Freeing one let CoreAudio call into it later: on the Mac Studio an
    /// `AVAudioIOUnit` property listener fired 51 s after its engine was replaced, as AirPods
    /// changed the default devices, and crashed Afterword (CBT-88). Bounded by `maxRetiredEngines`.
    private var retiredEngines: [any MacDictationMicInput] = []
    static let maxRetiredEngines = 256
    /// A burst of default input/output changes (AirPods connecting changes both, sometimes
    /// twice) rebuilds once, this long after the last one (CBT-88).
    static let routeChangeSettle: DispatchTimeInterval = .milliseconds(500)
    private var routeChangeGeneration = 0
    #if DEBUG
    /// `AFTERWORD_DICTATION_FIXTURE`, read once: when set, the microphone is never touched.
    private let fixturePath: String?
    private var fixtureTimer: DispatchSourceTimer?
    private var fixtureSamples: [Float]?
    #endif

    init(log: AppLog) {
        self.log = log
        #if DEBUG
        let path = ProcessInfo.processInfo.environment["AFTERWORD_DICTATION_FIXTURE"]
        fixturePath = (path?.isEmpty == false) ? path : nil
        #endif
    }

    deinit {
        let listeners = deviceListeners
        let queue = engineQueue
        for (address, block) in listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
        }
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    /// `shutdown()` was called after the last `prepare()`.
    private var isShutDown: Bool {
        stream.withLockUnchecked { $0.shutdownGeneration } != armedGeneration
    }

    /// The DEBUG fixture replaces the microphone (selected before any warm-up).
    private var usesFixture: Bool {
        #if DEBUG
        fixturePath != nil
        #else
        false
        #endif
    }

    // MARK: - Configuration

    /// Keep the engine running between dictations. After `shutdown()` this only records the
    /// choice; the next `prepare()` applies it.
    func setKeepWarm(_ keepWarm: Bool) {
        engineQueue.async { [self] in
            guard self.keepWarm != keepWarm else { return }
            self.keepWarm = keepWarm
            guard !isShutDown else { return }
            if keepWarm {
                startWarmEngineIfPossible()
            } else {
                stopEngineIfIdle()
            }
        }
    }

    func setPreferBuiltInMicWithBluetooth(_ prefer: Bool) {
        engineQueue.async { [self] in
            guard preferBuiltInMicWithBluetooth != prefer else { return }
            preferBuiltInMicWithBluetooth = prefer
            routeDidChange(reason: "device preference changed")
            publishActiveDeviceSnapshot()
        }
    }

    func setWhisperMode(_ enabled: Bool) {
        engineQueue.async { [self] in
            guard whisperMode != enabled else { return }
            whisperMode = enabled
            if pinnedMicrophone() != pinChoice {
                routeDidChange(reason: "Whisper Mode changed")
            }
            publishActiveDeviceSnapshot()
        }
    }

    /// Queries the effective input device (respecting `preferBuiltInMicWithBluetooth`) off-main and
    /// publishes `(deviceName, isBluetooth)` to `onDeviceChange` so Settings/HUD stay current even
    /// before the first capture.
    func refreshActiveDeviceInfo() {
        engineQueue.async { [self] in
            publishActiveDeviceSnapshot()
        }
    }

    /// Builds and prepares the engine ahead of the first press (no microphone use yet unless
    /// keepWarm). Safe to call repeatedly. The owner's explicit re-arm after `shutdown()`.
    func prepare() {
        let generation = stream.withLockUnchecked { $0.shutdownGeneration }
        engineQueue.async { [self] in
            armedGeneration = max(armedGeneration, generation)
            // A `shutdown()` after this call wins. The DEBUG fixture replaces the microphone:
            // never prepare or start the hardware.
            guard !isShutDown, !usesFixture else { return }
            installListenersIfNeeded()
            guard Self.authorizationStatus == .authorized else { return }
            if engine == nil || needsRebuild {
                do {
                    try rebuildEngine()
                } catch {
                    log.warning("Dictation microphone could not be prepared: \(error.localizedDescription)")
                    return
                }
            }
            if keepWarm {
                startWarmEngineIfPossible()
            }
        }
    }

    // MARK: - Capture

    /// Starts streaming to `sink`. Fast when prepared; never blocks the main thread on CoreAudio.
    func begin(sink: any MacDictationSampleSink) async throws {
        try await begin(sink: sink, muted: false)
    }

    /// `begin(sink:)` with the stream's initial mute state set atomically with its start (a Space
    /// held before the stream existed must not be lost). A `setMuted` while this begin is still
    /// queued changes that initial state. Throws `CaptureError.dictationOff` after `shutdown()`
    /// until the next `prepare()`.
    func begin(sink: any MacDictationSampleSink, muted: Bool) async throws {
        let token = stream.withLockUnchecked { state -> Int in
            state.beginToken += 1
            state.queuedBegins.append(QueuedBegin(token: state.beginToken, sink: sink, muted: muted))
            // The press `endTailNow` announced has arrived.
            state.beginExpectedUntil = nil
            return state.beginToken
        }
        do {
            #if DEBUG
            if let fixturePath {
                try await beginFixture(path: fixturePath, token: token)
                return
            }
            #endif
            switch Self.authorizationStatus {
            case .authorized:
                break
            case .notDetermined:
                guard await Self.requestAccess() else { throw CaptureError.microphoneDenied }
            default:
                throw CaptureError.microphoneDenied
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                engineQueue.async { [self] in
                    do {
                        try startStreaming(token: token)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch {
            // Never leave a queued claim (or a microphone kept running for it) behind.
            stream.withLockUnchecked { $0.dropQueuedBegin(token) }
            engineQueue.async { [self] in stopEngineIfIdle() }
            throw error
        }
    }

    /// A new press arrived while a previous `finish(tailMs:)` is still recording its tail: end
    /// that tail now (the finish returns its summary at once) so the next dictation's audio never
    /// goes to the previous sink; a finish that hasn't reached its tail yet gets none. The engine
    /// stays running for the `begin` that follows (up to `expectedBeginGrace`), so the new
    /// dictation doesn't pay a cold start: its first audio arrives through the pre-roll ring.
    func endTailNow() {
        stream.withLockUnchecked { state in
            state.tailCutToken = state.beginToken
            if state.streaming, state.tailing {
                state.endStream()
            }
            state.beginExpectedUntil = ContinuousClock.now.advanced(by: Self.expectedBeginGrace)
        }
    }

    /// Cancels only if the current (or queued) stream belongs to `sink` (identity); a newer
    /// dictation's stream is never touched.
    func cancel(ifSink sink: any MacDictationSampleSink) {
        let matched = stream.withLockUnchecked { state -> Bool in
            let queued = state.queuedBegins.count
            state.queuedBegins.removeAll { $0.sink === sink }
            var matched = state.queuedBegins.count != queued
            if state.streaming, let current = state.sink, current === sink {
                state.endStream()
                matched = true
            }
            return matched
        }
        guard matched else { return }
        engineQueue.async { [self] in
            stopFixtureIfIdle()
            stopEngineIfIdle()
        }
    }

    /// While muted, captured audio is dropped (the utterance continues on unmute). Applies to the
    /// newest dictation: a begin still queued starts in this state.
    func setMuted(_ muted: Bool) {
        stream.withLockUnchecked { state in
            if let newest = state.queuedBegins.indices.last, state.queuedBegins[newest].token > state.streamToken {
                state.queuedBegins[newest].muted = muted
                return
            }
            state.muted = muted
            // Quiet tracking restarts after a mute so the tail never judges muted time.
            state.samplesSinceSpeech = 0
            state.frameCarryCount = 0
        }
    }

    /// Adaptive tail, capped at `tailMs` from the call. First lets the audio captured up to the
    /// call (the release) arrive from the tap and be analyzed (at most `maxReleaseDrain`), then
    /// stops at once if its last ~100 ms are below the speech threshold, otherwise keeps capturing
    /// until ~120 ms of quiet or the cap. When `bypassAdaptiveTail` is `true` (Whisper Mode),
    /// bypasses `MacDictationSpeechDetector` early cutoffs and records the full bounded `tailMs`.
    /// Then stops streaming (and the engine, unless keepWarm or a new press is on its way). Ends
    /// only streams begun before this call.
    func finish(tailMs: Int, bypassAdaptiveTail: Bool = false) async -> MacDictationCaptureSummary {
        let releaseHostTime = mach_absolute_time()
        let clampedTailMs = min(max(tailMs, 0), 2_000)
        // The cap counts from release.
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(clampedTailMs))
        let tailEndHostTime = releaseHostTime &+ AVAudioTime.hostTime(forSeconds: Double(clampedTailMs) / 1_000.0)
        let finishToken = stream.withLockUnchecked { $0.beginToken }
        // A `begin` still queued behind CoreAudio work runs first, so its audio gets its tail.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            engineQueue.async { continuation.resume() }
        }
        let tailToken = stream.withLockUnchecked { state -> Int? in
            state.stoppedToken = max(state.stoppedToken, finishToken)
            state.queuedBegins.removeAll { $0.token <= finishToken }
            guard state.streaming, state.streamToken <= finishToken else { return nil }
            guard state.streamToken == finishToken else {
                // An older stream nobody finished: never leave it running, but it gets no tail.
                state.endStream()
                return nil
            }
            state.tailing = true
            return finishToken
        }
        if let tailToken {
            await recordTail(
                token: tailToken,
                releaseHostTime: releaseHostTime,
                tailEndHostTime: tailEndHostTime,
                deadline: deadline,
                bypassAdaptiveTail: bypassAdaptiveTail
            )
        }
        let summary = stream.withLockUnchecked { state -> MacDictationCaptureSummary in
            if state.streaming, state.streamToken <= finishToken {
                state.endStream()
            }
            return state.summary(of: finishToken)
        }
        engineQueue.async { [self] in
            stopFixtureIfIdle()
            stopEngineIfIdle()
            logTapBufferOnce()
        }
        return summary
    }

    /// Stops streaming immediately and discards (every stream and queued begin so far).
    func cancel() {
        stream.withLockUnchecked { state in
            state.stoppedToken = state.beginToken
            state.queuedBegins.removeAll()
            state.beginExpectedUntil = nil
            state.endStream()
        }
        engineQueue.async { [self] in
            stopFixtureIfIdle()
            stopEngineIfIdle()
        }
    }

    /// Tears the engine down (dictation disabled, app quitting) and clears Keep Warm. Until
    /// `prepare()` is called again nothing builds or starts the microphone, and `begin` throws.
    func shutdown() {
        stream.withLockUnchecked { state in
            state.shutdownGeneration += 1
            state.stoppedToken = state.beginToken
            state.queuedBegins.removeAll()
            state.beginExpectedUntil = nil
            state.endStream()
        }
        engineQueue.async { [self] in
            keepWarm = false
            #if DEBUG
            stopFixture()
            #endif
            removeListeners()
            tearDownEngine()
            needsRebuild = false
        }
    }

    var isCapturing: Bool {
        isStreaming
    }

    static var authorizationStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    // MARK: - Thresholds

    static let sampleRate: Double = 16_000
    /// Last ~100 ms below the speech threshold at release: stop at once.
    private static let quietToStopNowSamples = 1_600
    /// ~120 ms of quiet ends the adaptive tail.
    private static let quietToEndTailSamples = 1_920
    /// ~200 ms pre-roll kept while warm (and between a cut tail and the next begin).
    fileprivate static let prerollSamples = 3_200
    /// Level callbacks every 50 ms (~20 Hz).
    fileprivate static let levelWindowSamples = 800
    /// How long `endTailNow` keeps the engine running for the begin it announces.
    private static let expectedBeginGrace: Duration = .milliseconds(1_500)

    /// The release drain's bound: one tap buffer plus delivery slack (the release instant falls
    /// inside the buffer the tap delivers next).
    private var maxReleaseDrain: Duration {
        let bufferMs = stream.withLockUnchecked { $0.tapBufferMs } ?? 100
        return .milliseconds(Int(min(max(bufferMs + 40, 40), 160).rounded()))
    }

    private var isStreaming: Bool {
        stream.withLockUnchecked { $0.streaming }
    }

    // MARK: - Tail

    private func recordTail(
        token: Int,
        releaseHostTime: UInt64,
        tailEndHostTime: UInt64,
        deadline: ContinuousClock.Instant,
        bypassAdaptiveTail: Bool
    ) async {
        // 1. The tap delivers whole buffers after the fact: wait until audio captured up to the
        //    release has been analyzed, so a final syllable in the last buffer isn't judged by the
        //    quiet before it.
        let drainDeadline = ContinuousClock.now.advanced(by: maxReleaseDrain)
        var keepRecording = false
        while true {
            let verdict = stream.withLockUnchecked { state -> Bool? in
                guard state.streaming, state.streamToken == token, !state.muted, !state.hitLimit,
                      state.tailCutToken < token else { return false }
                guard state.capturedThroughHostTime >= releaseHostTime else { return nil }
                if bypassAdaptiveTail { return true }
                return state.samplesSinceSpeech < Self.quietToStopNowSamples
            }
            if let verdict {
                keepRecording = verdict
                break
            }
            if ContinuousClock.now >= drainDeadline || Task.isCancelled {
                // Decide on what has arrived.
                keepRecording = stream.withLockUnchecked { state in
                    guard state.streaming, state.streamToken == token, !state.muted, !state.hitLimit,
                          state.tailCutToken < token else { return false }
                    if bypassAdaptiveTail { return true }
                    return state.samplesSinceSpeech < Self.quietToStopNowSamples
                }
                break
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        guard keepRecording else { return }
        // 2. Normal mode: record until ~120 ms of quiet or the cap.
        //    Whisper Mode (`bypassAdaptiveTail`): ignore -52 dBFS quiet frames, record through the
        //    full bounded `tailPaddingMs` cap, then drain up to `maxReleaseDrain` so the final tap
        //    buffer covering `tailEndHostTime` is never clipped.
        while ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
            let done = stream.withLockUnchecked { state in
                let stopped = !state.streaming || state.streamToken != token || state.muted || state.hitLimit
                    || state.tailCutToken >= token
                if bypassAdaptiveTail { return stopped }
                return stopped || state.samplesSinceSpeech >= Self.quietToEndTailSamples
            }
            if done { return }
        }
        if bypassAdaptiveTail, !Task.isCancelled {
            let tailDrainDeadline = ContinuousClock.now.advanced(by: maxReleaseDrain)
            while ContinuousClock.now < tailDrainDeadline, !Task.isCancelled {
                let drained = stream.withLockUnchecked { state in
                    !state.streaming || state.streamToken != token || state.muted || state.hitLimit
                        || state.tailCutToken >= token || state.capturedThroughHostTime >= tailEndHostTime
                }
                if drained { break }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
    }

    // MARK: - Engine (engineQueue)

    private func startStreaming(token: Int) throws {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        guard !isShutDown else { throw CaptureError.dictationOff }
        // Cancelled or superseded while queued: don't touch the hardware for it.
        guard stream.withLockUnchecked({ $0.isQueued(token) }) else {
            stopEngineIfIdle()
            return
        }
        installListenersIfNeeded()
        if engine == nil || (needsRebuild && !isStreaming) {
            try rebuildEngine()
        }
        guard let engine else { throw CaptureError.noInputDevice }
        let wasRunning = engine.isRunning
        let deviceName = engineDeviceName
        let accepted = stream.withLockUnchecked { state -> Bool in
            // A finish/cancel that arrived while this begin waited means there's nothing to start.
            guard let entry = state.claimQueuedBegin(token) else { return false }
            state.startStream(sink: entry.sink, token: token, deviceName: deviceName, withPreroll: wasRunning, muted: entry.muted)
            return true
        }
        guard accepted else {
            stopEngineIfIdle()
            return
        }
        guard !wasRunning else { return }
        let start = ContinuousClock.now
        do {
            try engine.start()
        } catch {
            stream.withLockUnchecked { state in
                if state.streamToken == token { state.endStream() }
            }
            needsRebuild = true
            throw CaptureError.engineFailed(error.localizedDescription)
        }
        log.info("Dictation microphone started in \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms")
        logRouteDiagnostics(deviceID: engineDeviceID, tapFormat: engineTapFormat)
    }

    private func rebuildEngine() throws {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        guard !isShutDown else { throw CaptureError.dictationOff }
        guard !usesFixture else { throw CaptureError.engineFailed("the DEBUG fixture replaces the microphone") }
        tearDownEngine()
        guard Self.defaultDevice(kAudioHardwarePropertyDefaultInputDevice) != nil else {
            throw CaptureError.noInputDevice
        }
        let pinned = pinnedMicrophone()
        pinChoice = pinned
        if let pinned {
            do {
                try openPinnedMicrophone(pinned)
                return
            } catch {
                log.warning("Dictation could not open the USB microphone (\(error.localizedDescription)); recording from the default input")
            }
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode

        var deviceID = Self.currentDevice(of: input)
        if preferBuiltInMicWithBluetooth, let builtIn = Self.builtInMicrophoneForBluetoothRoute() {
            if Self.setCurrentDevice(builtIn, on: input) {
                deviceID = builtIn
                log.info("Dictation records from the built-in microphone (Bluetooth output)")
            } else {
                log.warning("Dictation could not switch to the built-in microphone")
            }
        }

        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CaptureError.noInputDevice
        }
        // ~20 ms buffers requested (AVAudioEngine may deliver larger ones; the first delivered
        // size is logged). `format: nil` taps whatever format the bus really has (it can lag a
        // device switch), and the converter follows each buffer's format, so a mismatch never
        // raises.
        let bufferSize = AVAudioFrameCount(max(256, (format.sampleRate * 0.02).rounded()))
        MacDictationAudioCapture.installTap(on: input, bufferSize: bufferSize, converter: MacDictationTapConverter(), capture: self)
        engine.prepare()

        adopt(MacDictationEngineInput(engine: engine), deviceID: deviceID, format: format)
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.engineQueue.async { self.engineConfigurationChanged() }
        }
        log.info("Dictation microphone prepared (\(Int(format.sampleRate)) Hz, \(format.channelCount) ch, \(bufferSize)-frame tap requested)")
        logRouteDiagnostics(deviceID: deviceID, tapFormat: format)
        notifyDeviceChange(name: engineDeviceName, isBluetooth: deviceID.map(Self.isBluetooth) ?? false)
    }

    /// Opens `device` alone through an input-only HAL unit, prepared but not started.
    private func openPinnedMicrophone(_ device: AudioDeviceID) throws {
        let converter = MacDictationTapConverter()
        let input = try MacDictationDeviceInput(device: device) { [weak self] buffer, hostTime in
            guard let self else { return }
            Self.deliver(buffer, hostTime: hostTime, converter: converter, capture: self)
        }
        adopt(input, deviceID: device, format: input.format)
        let name = engineDeviceName ?? "unnamed"
        log.info("Dictation microphone prepared (\(Int(input.format.sampleRate)) Hz, \(input.format.channelCount) ch, USB microphone \"\(name)\" opened by device, not the default input)")
        logRouteDiagnostics(deviceID: device, tapFormat: input.format)
        notifyDeviceChange(name: engineDeviceName, isBluetooth: false)
    }

    private func adopt(_ input: any MacDictationMicInput, deviceID: AudioDeviceID?, format: AVAudioFormat) {
        engine = input
        engineDeviceID = deviceID
        engineDeviceName = deviceID.flatMap(Self.deviceName)
        engineTapFormat = format
        needsRebuild = false
        tapBufferLogged = false
        stream.withLockUnchecked { state in
            state.clearPreroll()
            state.tapBufferMs = nil
        }
    }

    /// Installed from a nonisolated static so the tap block never inherits actor isolation.
    private static func installTap(
        on input: AVAudioInputNode,
        bufferSize: AVAudioFrameCount,
        converter: MacDictationTapConverter,
        capture: MacDictationAudioCapture
    ) {
        input.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { [weak capture] buffer, when in
            guard let capture else { return }
            deliver(buffer, hostTime: when.isHostTimeValid ? when.hostTime : nil, converter: converter, capture: capture)
        }
    }

    /// One captured buffer (audio thread): `hostTime` is its first sample's, when known.
    private static func deliver(
        _ buffer: AVAudioPCMBuffer,
        hostTime: UInt64?,
        converter: MacDictationTapConverter,
        capture: MacDictationAudioCapture
    ) {
        let rate = buffer.format.sampleRate
        let seconds = rate > 0 ? Double(buffer.frameLength) / rate : 0
        // Host time just past this buffer's last sample: what the release drain waits for.
        let capturedThrough = hostTime.map { $0 &+ AVAudioTime.hostTime(forSeconds: seconds) } ?? mach_absolute_time()
        converter.convert(buffer) { samples in
            capture.process(samples)
        }
        capture.markCaptured(throughHostTime: capturedThrough, bufferMs: seconds * 1_000)
    }

    private func tearDownEngine() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        guard let engine else { return }
        engine.tearDown()
        // Never freed: a listener CoreAudio still holds can call into it later (CBT-88).
        retiredEngines.append(engine)
        if retiredEngines.count > Self.maxRetiredEngines { retiredEngines.removeFirst() }
        self.engine = nil
        engineDeviceID = nil
        engineDeviceName = nil
        engineTapFormat = nil
        stream.withLockUnchecked { $0.clearPreroll() }
    }

    private func startWarmEngineIfPossible() {
        guard keepWarm, !isShutDown, !usesFixture, Self.authorizationStatus == .authorized else { return }
        do {
            if engine == nil || (needsRebuild && !isStreaming) {
                try rebuildEngine()
            }
            if let engine, !engine.isRunning {
                stream.withLockUnchecked { $0.clearPreroll() }
                try engine.start()
            }
        } catch {
            needsRebuild = true
            log.warning("Dictation microphone could not stay warm: \(error.localizedDescription)")
        }
    }

    /// Stops the microphone unless something still needs it: a stream, a queued begin, or a press
    /// `endTailNow` announced (re-checked when its grace ends). Never starts anything after
    /// `shutdown()`.
    private func stopEngineIfIdle() {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        guard !isShutDown else { return }
        let (busy, expectedUntil) = stream.withLockUnchecked { state in
            (state.streaming || !state.queuedBegins.isEmpty, state.beginExpectedUntil)
        }
        guard !busy else { return }
        if let expectedUntil {
            let remaining = ContinuousClock.now.duration(to: expectedUntil)
            if remaining > .zero {
                let delayMs = MacDictationTranscriber.milliseconds(remaining) + 5
                engineQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                    self?.stopEngineIfIdle()
                }
                return
            }
            stream.withLockUnchecked { state in
                if state.beginExpectedUntil == expectedUntil { state.beginExpectedUntil = nil }
            }
        }
        stopEngineUnlessWarm()
    }

    private func stopEngineUnlessWarm() {
        guard !isShutDown, !isStreaming else { return }
        if needsRebuild {
            routeDidChange(reason: "deferred rebuild")
            return
        }
        if !keepWarm {
            stopEngineKeepingPrepared()
        } else if engine?.isRunning != true {
            startWarmEngineIfPossible()
        }
    }

    /// Stops the microphone but keeps the graph prepared so the next press starts fast.
    private func stopEngineKeepingPrepared() {
        guard let engine, engine.isRunning else { return }
        engine.stopKeepingPrepared()
        stream.withLockUnchecked { $0.clearPreroll() }
    }

    private func logTapBufferOnce() {
        guard !tapBufferLogged, let bufferMs = stream.withLockUnchecked({ $0.tapBufferMs }) else { return }
        tapBufferLogged = true
        log.info("Dictation microphone delivers \(String(format: "%.1f", bufferMs)) ms buffers (release drain bound \(MacDictationTranscriber.milliseconds(maxReleaseDrain)) ms)")
    }

    private func engineConfigurationChanged() {
        guard !isShutDown else { return }
        // Still running: nothing was lost, and the tap converts whatever format now arrives. A
        // press on a microphone chosen by device (the built-in one beside AirPods) gets this
        // notification about 35 ms after starting, with the audio still flowing (CBT-74).
        if engine?.isRunning == true {
            log.info("Dictation microphone configuration changed; still running")
            return
        }
        let (wasStreaming, callback) = stream.withLockUnchecked { state -> (Bool, (@MainActor @Sendable (String) -> Void)?) in
            guard state.streaming else { return (false, nil) }
            state.endStream()
            return (true, state.onInterruption)
        }
        if wasStreaming {
            log.warning("Dictation microphone configuration changed mid-capture")
            if let callback {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { callback("The microphone changed while dictating") }
                }
            }
        }
        // Never rebuilt from here: a new engine's own setup can post this notification again, so
        // rebuilding at once loops. Preparing the input flips AirPods to the hands-free profile
        // and back; on the Mac Studio a USB microphone then did it about 9 times a second for
        // hours (CBT-74). The hardware goes now; the next press or default-device change builds a
        // fresh engine (with Keep Warm, it keeps running again from the next press).
        needsRebuild = true
        tearDownEngine()
        log.info("Dictation microphone released (engine configuration changed); rebuilt when next needed")
    }

    /// A default input or output change marks the engine for rebuild, and the new one is built once
    /// the burst settles (`routeChangeSettle`), not once per change. A press meanwhile builds it
    /// itself (`needsRebuild`).
    private func defaultDeviceChanged(reason: String) {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        guard !isShutDown, !usesFixture else { return }
        guard engine != nil || needsRebuild else { return }
        needsRebuild = true
        routeChangeGeneration += 1
        let generation = routeChangeGeneration
        engineQueue.asyncAfter(deadline: .now() + Self.routeChangeSettle) { [weak self] in
            guard let self, self.routeChangeGeneration == generation, self.needsRebuild else { return }
            self.routeDidChange(reason: reason)
        }
    }

    /// Default input/output changed (or the preference did): rebuild now when idle, else after.
    private func routeDidChange(reason: String) {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        guard !isShutDown, !usesFixture else { return }
        guard engine != nil || needsRebuild else { return }
        guard !isStreaming else {
            needsRebuild = true
            return
        }
        guard Self.authorizationStatus == .authorized else {
            tearDownEngine()
            needsRebuild = true
            return
        }
        do {
            try rebuildEngine()
            log.info("Dictation microphone rebuilt (\(reason))")
            if keepWarm {
                startWarmEngineIfPossible()
            }
        } catch {
            needsRebuild = true
            log.warning("Dictation microphone rebuild failed (\(reason)): \(error.localizedDescription)")
        }
    }

    private func installListenersIfNeeded() {
        guard !listenersInstalled else { return }
        listenersInstalled = true
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                // Delivered on `engineQueue`.
                self?.defaultDeviceChanged(reason: selector == kAudioHardwarePropertyDefaultInputDevice
                    ? "default input changed" : "default output changed")
            }
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, engineQueue, block)
            if status == noErr {
                deviceListeners.append((address, block))
            }
        }
        // A USB microphone plugged in or out doesn't change the defaults.
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.microphonesChanged()
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, engineQueue, block) == noErr {
            deviceListeners.append((address, block))
        }
    }

    /// The device list changed (on `engineQueue`): rebuild only when the USB microphone choice did.
    private func microphonesChanged() {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        guard !isShutDown, !usesFixture else { return }
        let pinned = pinnedMicrophone()
        guard pinned != pinChoice else { return }
        routeDidChange(reason: pinned == nil ? "USB microphone gone" : "USB microphone connected")
    }

    private func removeListeners() {
        for (address, block) in deviceListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, engineQueue, block)
        }
        deviceListeners.removeAll()
        listenersInstalled = false
    }

    // MARK: - Audio thread

    /// One converted 16 kHz mono chunk from the tap (or the DEBUG fixture).
    fileprivate func process(_ samples: UnsafeBufferPointer<Float>) {
        guard !samples.isEmpty else { return }
        var levels: [Float] = []
        var limitCallback: (@MainActor @Sendable () -> Void)?
        let levelCallback: (@MainActor @Sendable (Float) -> Void)? = stream.withLockUnchecked { state in
            state.process(samples, levels: &levels, limitCallback: &limitCallback)
            return state.onLevel
        }
        if let levelCallback, !levels.isEmpty {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    for level in levels { levelCallback(level) }
                }
            }
        }
        if let limitCallback {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { limitCallback() }
            }
        }
    }

    /// Everything captured up to `hostTime` has been through `process`.
    fileprivate func markCaptured(throughHostTime hostTime: UInt64, bufferMs: Double) {
        stream.withLockUnchecked { state in
            state.capturedThroughHostTime = max(state.capturedThroughHostTime, hostTime)
            state.tapBufferMs = bufferMs
        }
    }

    // MARK: - DEBUG fixture

    private func stopFixtureIfIdle() {
        #if DEBUG
        if !isStreaming { stopFixture() }
        #endif
    }

    #if DEBUG
    private func beginFixture(path: String, token: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            engineQueue.async { [self] in
                do {
                    guard !isShutDown else { throw CaptureError.dictationOff }
                    let samples: [Float]
                    if let cached = fixtureSamples {
                        samples = cached
                    } else {
                        do {
                            samples = try MacDictationAudioFile.read16kMono(URL(fileURLWithPath: path))
                        } catch {
                            throw CaptureError.engineFailed("Fixture: \(error.localizedDescription)")
                        }
                        fixtureSamples = samples
                    }
                    let accepted = stream.withLockUnchecked { state -> Bool in
                        guard let entry = state.claimQueuedBegin(token) else { return false }
                        state.startStream(sink: entry.sink, token: token, deviceName: "Fixture", withPreroll: false, muted: entry.muted)
                        return true
                    }
                    if accepted {
                        startFixtureTimer(samples)
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Real-time paced: every 20 ms delivers what the wall clock says is due, then silence.
    private func startFixtureTimer(_ samples: [Float]) {
        stopFixture()
        let timer = DispatchSource.makeTimerSource(queue: engineQueue)
        let start = ContinuousClock.now
        let cursor = FixtureCursor()
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let elapsed = ContinuousClock.now - start
            let due = Int(Double(elapsed.components.seconds) * Self.sampleRate
                + Double(elapsed.components.attoseconds) / 1e18 * Self.sampleRate)
            let delivered = cursor.delivered
            guard due > delivered else { return }
            var chunk = [Float](repeating: 0, count: due - delivered)
            if delivered < samples.count {
                let end = min(samples.count, due)
                chunk.replaceSubrange(0..<(end - delivered), with: samples[delivered..<end])
            }
            cursor.delivered = due
            chunk.withUnsafeBufferPointer { self.process($0) }
            self.markCaptured(throughHostTime: mach_absolute_time(), bufferMs: Double(chunk.count) / Self.sampleRate * 1_000)
        }
        fixtureTimer = timer
        timer.resume()
    }

    private func stopFixture() {
        fixtureTimer?.cancel()
        fixtureTimer = nil
    }

    /// Touched only by the fixture timer on `engineQueue`.
    private final class FixtureCursor: @unchecked Sendable {
        var delivered = 0
    }
    #endif

    // MARK: - CoreAudio devices

    private static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func transportType(of device: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return nil }
        return transport
    }

    private static func transportName(of device: AudioDeviceID) -> String {
        guard let transport = transportType(of: device) else { return "unknown" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "builtIn"
        case kAudioDeviceTransportTypeBluetooth: return "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "bluetoothLE"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeAirPlay: return "airPlay"
        case kAudioDeviceTransportTypeDisplayPort: return "displayPort"
        case kAudioDeviceTransportTypeHDMI: return "hdmi"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless:
            return "continuity"
        default:
            return String(format: "0x%08x", transport)
        }
    }

    private static func nominalSampleRate(of device: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0 else { return nil }
        return rate
    }

    private static func inputLatencyMs(of device: AudioDeviceID, sampleRate: Double?) -> Double? {
        guard let rate = sampleRate ?? nominalSampleRate(of: device), rate > 0 else { return nil }
        func readUInt32(_ selector: AudioObjectPropertySelector) -> UInt32 {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return 0 }
            return value
        }
        let frames = UInt64(readUInt32(kAudioDevicePropertyLatency))
            + UInt64(readUInt32(kAudioDevicePropertySafetyOffset))
            + UInt64(readUInt32(kAudioDevicePropertyBufferFrameSize))
        guard frames > 0 else { return nil }
        return Double(frames) / rate * 1_000
    }

    private func logRouteDiagnostics(deviceID: AudioDeviceID?, tapFormat: AVAudioFormat?) {
        let resolvedDevice = deviceID ?? Self.defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        let hwRate = resolvedDevice.flatMap(Self.nominalSampleRate)
        let diag = AudioRouteDiagnostics(
            surface: "mac-ptt",
            deviceName: resolvedDevice.flatMap(Self.deviceName),
            transport: resolvedDevice.map(Self.transportName),
            hardwareSampleRate: hwRate,
            tapSampleRate: tapFormat?.sampleRate,
            tapChannels: tapFormat.map { Int($0.channelCount) },
            inputLatencyMs: resolvedDevice.flatMap { Self.inputLatencyMs(of: $0, sampleRate: hwRate) },
            ioBufferMs: stream.withLockUnchecked { $0.tapBufferMs },
            whisperMode: whisperMode,
            preferBuiltInWithBluetooth: preferBuiltInMicWithBluetooth
        )
        log.info(diag.logLine)
    }

    private func publishActiveDeviceSnapshot() {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        let resolved: AudioDeviceID?
        if let engineDeviceID {
            resolved = engineDeviceID
        } else if let pinned = pinnedMicrophone() {
            resolved = pinned
        } else if preferBuiltInMicWithBluetooth, let builtIn = Self.builtInMicrophoneForBluetoothRoute() {
            resolved = builtIn
        } else {
            resolved = Self.defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        }
        notifyDeviceChange(
            name: resolved.flatMap(Self.deviceName),
            isBluetooth: resolved.map(Self.isBluetooth) ?? false
        )
    }

    private func notifyDeviceChange(name: String?, isBluetooth: Bool) {
        let callback = stream.withLockUnchecked { $0.onDeviceChange }
        guard let callback else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                callback(name, isBluetooth)
            }
        }
    }

    private static func isBluetooth(_ device: AudioDeviceID) -> Bool {
        guard let transport = transportType(of: device) else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func hasInputStreams(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return false }
        return size >= UInt32(MemoryLayout<AudioStreamID>.size)
    }

    private static func allDevices() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return [] }
        return devices
    }

    fileprivate static func deviceName(_ device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr,
              let name else { return nil }
        return name.takeRetainedValue() as String
    }

    /// The USB microphone push-to-talk records from instead of the default input (CBT-80), or nil:
    /// none connected, the default input already is one (the engine records it as before), or
    /// Whisper Mode (it wants the headset's own microphone).
    private func pinnedMicrophone() -> AudioDeviceID? {
        guard !whisperMode else { return nil }
        let defaultInput = Self.defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        if let defaultInput, Self.transportType(of: defaultInput) == kAudioDeviceTransportTypeUSB {
            return nil
        }
        return Self.allDevices().first { device in
            Self.transportType(of: device) == kAudioDeviceTransportTypeUSB && Self.hasInputStreams(device)
        }
    }

    /// The built-in microphone when the default output and input are both Bluetooth, else nil.
    private static func builtInMicrophoneForBluetoothRoute() -> AudioDeviceID? {
        guard let output = defaultDevice(kAudioHardwarePropertyDefaultOutputDevice), isBluetooth(output),
              let input = defaultDevice(kAudioHardwarePropertyDefaultInputDevice), isBluetooth(input) else {
            return nil
        }
        return allDevices().first { device in
            transportType(of: device) == kAudioDeviceTransportTypeBuiltIn && hasInputStreams(device)
        }
    }

    private static func currentDevice(of input: AVAudioInputNode) -> AudioDeviceID? {
        guard let unit = input.audioUnit else { return defaultDevice(kAudioHardwarePropertyDefaultInputDevice) }
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &deviceID, &size)
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
        }
        return deviceID
    }

    private static func setCurrentDevice(_ device: AudioDeviceID, on input: AVAudioInputNode) -> Bool {
        guard let unit = input.audioUnit else { return false }
        var deviceID = device
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        return status == noErr
    }
}

// MARK: - Microphone sources (engineQueue)

/// What the push-to-talk microphone records from: the default input's `AVAudioEngine`, or one
/// USB microphone opened by device. Called on the capture's `engineQueue` only.
private protocol MacDictationMicInput: AnyObject {
    var isRunning: Bool { get }
    func start() throws
    /// Stops the microphone but stays ready to start fast.
    func stopKeepingPrepared()
    /// Stops and lets the hardware go.
    func tearDown()
}

private final class MacDictationEngineInput: MacDictationMicInput {
    let engine: AVAudioEngine

    init(engine: AVAudioEngine) {
        self.engine = engine
    }

    var isRunning: Bool { engine.isRunning }

    func start() throws {
        try engine.start()
    }

    func stopKeepingPrepared() {
        engine.stop()
        engine.prepare()
    }

    func tearDown() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        // Kept alive afterwards (`retiredEngines`), so it must not hold the hardware.
        engine.reset()
    }
}

/// One microphone opened by device through an input-only HAL unit (CBT-80). `AVAudioEngine` always
/// opens the default input first: on the Mac Studio, with AirPods as the default, switching its
/// input to the USB microphone flipped the AirPods to hands-free and back, took 1.7 to 3 s, and kept
/// the AirPods' 24 kHz format on the 48 kHz device, so the engine wouldn't start (-10868). This
/// unit opens only the chosen device and never an output.
private final class MacDictationDeviceInput: MacDictationMicInput, @unchecked Sendable {
    /// Called on the HAL I/O thread with each buffer and its first sample's host time, when known.
    typealias BufferHandler = @Sendable (AVAudioPCMBuffer, UInt64?) -> Void

    let format: AVAudioFormat
    private let unit: AudioUnit
    /// Rendered into on the I/O thread only.
    private let buffer: AVAudioPCMBuffer
    private let onBuffer: BufferHandler

    init(device: AudioDeviceID, onBuffer: @escaping BufferHandler) throws {
        let (unit, format) = try Self.openInputUnit(device: device)
        var maxFrames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &size)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(maxFrames, 8_192)) else {
            AudioComponentInstanceDispose(unit)
            throw MacDictationAudioCapture.CaptureError.engineFailed("could not allocate the capture buffer")
        }
        self.unit = unit
        self.format = format
        self.buffer = buffer
        self.onBuffer = onBuffer
        // From here a throw runs `deinit`, which disposes the unit.
        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, timeStamp, _, frames, _ in
                Unmanaged<MacDictationDeviceInput>.fromOpaque(refCon).takeUnretainedValue()
                    .render(flags: flags, timeStamp: timeStamp, frames: frames)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        try Self.check(
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
            "install the input callback"
        )
        try Self.check(AudioUnitInitialize(unit), "prepare the microphone")
    }

    deinit {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    var isRunning: Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &size) == noErr else {
            return false
        }
        return running != 0
    }

    func start() throws {
        try Self.check(AudioOutputUnitStart(unit), "start the microphone")
    }

    func stopKeepingPrepared() {
        AudioOutputUnitStop(unit)
    }

    func tearDown() {
        // Returns once the I/O thread is out of the callback; `deinit` disposes the unit.
        AudioOutputUnitStop(unit)
    }

    private func render(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        frames: UInt32
    ) -> OSStatus {
        guard frames > 0, frames <= buffer.frameCapacity else { return noErr }
        buffer.frameLength = frames
        let status = AudioUnitRender(unit, flags, timeStamp, 1, frames, buffer.mutableAudioBufferList)
        guard status == noErr else { return status }
        let stamp = timeStamp.pointee
        onBuffer(buffer, stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : nil)
        return noErr
    }

    /// An initialized-ready HAL unit with input on `device` and no output, delivering Float32
    /// non-interleaved at the device's own rate and channel count (the tap converter downmixes).
    private static func openInputUnit(device: AudioDeviceID) throws -> (AudioUnit, AVAudioFormat) {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw MacDictationAudioCapture.CaptureError.engineFailed("no HAL audio unit")
        }
        var created: AudioUnit?
        try check(AudioComponentInstanceNew(component, &created), "open the HAL audio unit")
        guard let unit = created else {
            throw MacDictationAudioCapture.CaptureError.engineFailed("no HAL audio unit")
        }
        do {
            let flagSize = UInt32(MemoryLayout<UInt32>.size)
            var enable: UInt32 = 1
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enable, flagSize), "enable input")
            var disable: UInt32 = 0
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disable, flagSize), "disable output")
            var deviceID = device
            try check(
                AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)),
                "select the microphone"
            )
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size), "read the microphone format")
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0,
                  let format = AVAudioFormat(
                      commonFormat: .pcmFormatFloat32,
                      sampleRate: hardware.mSampleRate,
                      channels: AVAudioChannelCount(hardware.mChannelsPerFrame),
                      interleaved: false
                  ) else {
                throw MacDictationAudioCapture.CaptureError.noInputDevice
            }
            var client = format.streamDescription.pointee
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, size), "set the capture format")
            return (unit, format)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else {
            throw MacDictationAudioCapture.CaptureError.engineFailed("could not \(step) (\(status))")
        }
    }
}

// MARK: - Stream state (guarded by the capture's lock)

/// A `begin` waiting for the engine queue.
private struct QueuedBegin {
    var token: Int
    var sink: any MacDictationSampleSink
    var muted: Bool
}

private struct StreamState {
    var onLevel: (@MainActor @Sendable (Float) -> Void)?
    var onInterruption: (@MainActor @Sendable (String) -> Void)?
    var onLimitReached: (@MainActor @Sendable () -> Void)?
    var onDeviceChange: (@MainActor @Sendable (String?, Bool) -> Void)?

    var streaming = false
    var sink: (any MacDictationSampleSink)?
    var muted = false
    /// Each `begin` takes the next token. `streamToken` is the begin whose stream is (or last
    /// was) current; begins at or below `stoppedToken` were covered by a finish/cancel/shutdown.
    var beginToken = 0
    var streamToken = 0
    var stoppedToken = 0
    /// Bumped by every `shutdown()` (see `MacDictationAudioCapture.armedGeneration`).
    var shutdownGeneration = 0
    /// Begins not started yet (newest last).
    var queuedBegins: [QueuedBegin] = []
    /// `endTailNow`: streams begun at or before this token get no (further) tail.
    var tailCutToken = 0
    /// A finish is recording this stream's tail.
    var tailing = false
    /// `endTailNow` announced a press: keep the engine running for its begin until then.
    var beginExpectedUntil: ContinuousClock.Instant?
    /// The previous stream's summary once it ended (the next stream resets the live fields).
    var endedSummary: (token: Int, summary: MacDictationCaptureSummary)?
    /// Host time just past the last sample `process` has seen (the release drain waits on it).
    var capturedThroughHostTime: UInt64 = 0
    /// Duration of the last delivered tap buffer (or fixture chunk).
    var tapBufferMs: Double?
    var prerollPending = false

    // This dictation.
    var deliveredSamples = 0
    var peakLevel: Float = 0
    var hitLimit = false
    var deviceName: String?

    // Tail tracking.
    var detector = MacDictationSpeechDetector()
    var frameCarry = [Float](repeating: 0, count: MacDictationSpeechDetector.frameSamples)
    var frameCarryCount = 0
    var samplesSinceSpeech = 0

    // Level metering.
    var levelSumSquares: Float = 0
    var levelCount = 0

    // Pre-roll ring (filled whenever the engine runs without a stream).
    var preroll = [Float](repeating: 0, count: MacDictationAudioCapture.prerollSamples)
    var prerollWrite = 0
    var prerollFilled = 0

    static let maxSamples = Int(MacDictationPreferences.maxUtteranceSeconds * MacDictationAudioCapture.sampleRate)

    var summary: MacDictationCaptureSummary {
        MacDictationCaptureSummary(
            durationMs: Int((Double(deliveredSamples) / MacDictationAudioCapture.sampleRate * 1_000).rounded()),
            peakLevel: peakLevel,
            hitLimit: hitLimit,
            deviceName: deviceName
        )
    }

    /// The summary of the stream `token`'s begin started (none if it never started).
    func summary(of token: Int) -> MacDictationCaptureSummary {
        if streamToken == token { return summary }
        if let ended = endedSummary, ended.token == token { return ended.summary }
        return .none
    }

    func isQueued(_ token: Int) -> Bool {
        queuedBegins.contains { $0.token == token }
    }

    mutating func dropQueuedBegin(_ token: Int) {
        queuedBegins.removeAll { $0.token == token }
    }

    /// Removes `token`'s queued begin and returns it if it may still start.
    mutating func claimQueuedBegin(_ token: Int) -> QueuedBegin? {
        guard let index = queuedBegins.firstIndex(where: { $0.token == token }) else { return nil }
        let entry = queuedBegins.remove(at: index)
        guard token > stoppedToken, token > streamToken else { return nil }
        return entry
    }

    mutating func startStream(sink: any MacDictationSampleSink, token: Int, deviceName: String?, withPreroll: Bool, muted: Bool) {
        if streaming {
            endedSummary = (streamToken, summary)
        }
        self.sink = sink
        streamToken = token
        self.deviceName = deviceName
        streaming = true
        tailing = false
        self.muted = muted
        prerollPending = withPreroll
        deliveredSamples = 0
        peakLevel = 0
        hitLimit = false
        samplesSinceSpeech = 0
        frameCarryCount = 0
        levelSumSquares = 0
        levelCount = 0
    }

    mutating func endStream() {
        if streaming {
            endedSummary = (streamToken, summary)
        }
        streaming = false
        tailing = false
        sink = nil
        prerollPending = false
        muted = false
        clearPreroll()
    }

    mutating func clearPreroll() {
        prerollWrite = 0
        prerollFilled = 0
    }

    mutating func process(
        _ samples: UnsafeBufferPointer<Float>,
        levels: inout [Float],
        limitCallback: inout (@MainActor @Sendable () -> Void)?
    ) {
        guard streaming else {
            writePreroll(samples)
            return
        }
        guard let sink, !hitLimit else { return }
        if prerollPending {
            prerollPending = false
            if !muted, prerollFilled > 0 {
                let preroll = readPreroll()
                clearPreroll()
                deliver(preroll, to: sink, levels: &levels)
            }
        }
        if muted {
            levels.append(0)
            return
        }
        let remaining = Self.maxSamples - deliveredSamples
        let chunk = Array(samples.prefix(max(0, remaining)))
        if !chunk.isEmpty {
            deliver(chunk, to: sink, levels: &levels)
        }
        // Fires once per stream (`hitLimit` stops delivery until the next stream).
        if deliveredSamples >= Self.maxSamples, !hitLimit {
            hitLimit = true
            limitCallback = onLimitReached
        }
    }

    private mutating func deliver(_ chunk: [Float], to sink: any MacDictationSampleSink, levels: inout [Float]) {
        sink.append(chunk)
        deliveredSamples += chunk.count
        chunk.withUnsafeBufferPointer { buffer in
            for sample in buffer {
                levelSumSquares += sample * sample
                levelCount += 1
                if levelCount >= MacDictationAudioCapture.levelWindowSamples {
                    let level = MacDictationSpeechDetector.level(
                        dB: MacDictationSpeechDetector.decibels(meanSquare: levelSumSquares / Float(levelCount))
                    )
                    levels.append(level)
                    peakLevel = max(peakLevel, level)
                    levelSumSquares = 0
                    levelCount = 0
                }
                frameCarry[frameCarryCount] = sample
                frameCarryCount += 1
                if frameCarryCount == MacDictationSpeechDetector.frameSamples {
                    let isSpeech = frameCarry.withUnsafeBufferPointer { detector.isSpeech($0) }
                    samplesSinceSpeech = isSpeech ? 0 : samplesSinceSpeech + frameCarryCount
                    frameCarryCount = 0
                }
            }
        }
    }

    private mutating func writePreroll(_ samples: UnsafeBufferPointer<Float>) {
        let capacity = preroll.count
        for sample in samples.suffix(capacity) {
            preroll[prerollWrite] = sample
            prerollWrite = (prerollWrite + 1) % capacity
        }
        prerollFilled = min(capacity, prerollFilled + samples.count)
        // Keep the noise floor calibrated while warm.
        var index = samples.startIndex
        let frame = MacDictationSpeechDetector.frameSamples
        while index + frame <= samples.endIndex {
            _ = detector.isSpeech(UnsafeBufferPointer(rebasing: samples[index..<(index + frame)]))
            index += frame
        }
    }

    private func readPreroll() -> [Float] {
        let capacity = preroll.count
        guard prerollFilled > 0 else { return [] }
        let start = (prerollWrite - prerollFilled + capacity) % capacity
        return (0..<prerollFilled).map { preroll[(start + $0) % capacity] }
    }
}

// MARK: - Tap conversion (audio thread only)

/// Converts the input device's format to 16 kHz mono Float32 on the tap thread.
private final class MacDictationTapConverter: @unchecked Sendable {
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: MacDictationAudioCapture.sampleRate,
        channels: 1,
        interleaved: false
    )
    private var outputBuffer: AVAudioPCMBuffer?

    func convert(_ buffer: AVAudioPCMBuffer, deliver: (UnsafeBufferPointer<Float>) -> Void) {
        guard buffer.frameLength > 0, let outputFormat else { return }
        if converter == nil || inputFormat != buffer.format {
            guard let created = AVAudioConverter(from: buffer.format, to: outputFormat) else { return }
            created.downmix = true
            converter = created
            inputFormat = buffer.format
        }
        guard let converter else { return }
        let ratio = MacDictationAudioCapture.sampleRate / max(1, buffer.format.sampleRate)
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        if outputBuffer == nil || outputBuffer!.frameCapacity < capacity {
            outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity)
        }
        guard let output = outputBuffer else { return }
        var provided = false
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard error == nil, status != .error else { return }
            if output.frameLength > 0, let channel = output.floatChannelData?[0] {
                deliver(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            }
            if status != .haveData || output.frameLength == 0 {
                return
            }
        }
    }
}

// MARK: - Speech detection (shared with the phrase segmenter)

/// Frame-level speech/quiet classifier with an adaptive noise floor: a 20 ms frame is speech when
/// its RMS is ~12 dB over the tracked floor (clamped to -52...-30 dBFS). The floor follows quiet
/// frames down at once and rises slowly (~1.5 dB/s) through speech.
struct MacDictationSpeechDetector: Sendable {
    static let frameSamples = 320
    private(set) var noiseFloorDB: Float = -60

    var thresholdDB: Float { min(max(noiseFloorDB + 12, -52), -30) }

    static func decibels(meanSquare: Float) -> Float {
        guard meanSquare > 1e-12 else { return -120 }
        return 10 * log10(meanSquare)
    }

    static func decibels(of frame: UnsafeBufferPointer<Float>) -> Float {
        guard !frame.isEmpty else { return -120 }
        var sum: Float = 0
        for sample in frame { sum += sample * sample }
        return decibels(meanSquare: sum / Float(frame.count))
    }

    /// Perceptual 0...1: -60 dBFS → 0, 0 dBFS → 1.
    static func level(dB: Float) -> Float {
        min(max((dB + 60) / 60, 0), 1)
    }

    mutating func isSpeech(_ frame: UnsafeBufferPointer<Float>) -> Bool {
        isSpeech(dB: Self.decibels(of: frame))
    }

    mutating func isSpeech(dB: Float) -> Bool {
        let db = max(dB, -90)
        if db < noiseFloorDB {
            noiseFloorDB = db
        } else {
            noiseFloorDB = min(noiseFloorDB + 0.03, -30)
        }
        return db > thresholdDB
    }
}

// MARK: - Audio files (DEBUG fixture and the latency bench)

enum MacDictationAudioFile {
    /// Reads any audio file AVFoundation can open as 16 kHz mono Float32 samples.
    static func read16kMono(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let inputFormat = file.processingFormat
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: MacDictationAudioCapture.sampleRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        converter.downmix = true
        let readFrames: AVAudioFrameCount = 16_384
        guard let readBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: readFrames) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let ratio = MacDictationAudioCapture.sampleRate / max(1, inputFormat.sampleRate)
        let outCapacity = AVAudioFrameCount((Double(readFrames) * ratio).rounded(.up)) + 256
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outCapacity) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var samples: [Float] = []
        samples.reserveCapacity(Int(Double(file.length) * ratio) + 1_024)
        var endOfFile = false
        var readError: Error?
        while true {
            outBuffer.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if endOfFile || file.framePosition >= file.length {
                    endOfFile = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: readBuffer, frameCount: readFrames)
                } catch {
                    readError = error
                    endOfFile = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if readBuffer.frameLength == 0 {
                    endOfFile = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return readBuffer
            }
            if let error { throw error }
            if let readError { throw readError }
            if outBuffer.frameLength > 0, let channel = outBuffer.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(outBuffer.frameLength)))
            }
            if status == .endOfStream || status == .error { break }
        }
        return samples
    }
}
#endif
