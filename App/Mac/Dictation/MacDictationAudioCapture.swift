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
/// - Device policy: with `preferBuiltInMicWithBluetooth`, when the default output is Bluetooth
///   and the default input is that headset, it records from the built-in microphone instead so
///   AirPods don't drop to the hands-free profile.
/// - Rebuilds itself on `AVAudioEngineConfigurationChange` / default-device changes; reports a
///   mid-capture loss through `onInterruption`.
/// - DEBUG only: with `AFTERWORD_DICTATION_FIXTURE=/path/to/audio` set, `begin` streams that file
///   (16 kHz mono, real-time paced, then silence) instead of the microphone, for automated tests.
final class MacDictationAudioCapture: @unchecked Sendable {
    enum CaptureError: LocalizedError, Equatable {
        case microphoneDenied
        case noInputDevice
        case engineFailed(String)

        var errorDescription: String? {
            switch self {
            case .microphoneDenied: "Allow Afterword to use the microphone in System Settings"
            case .noInputDevice: "No microphone is available"
            case .engineFailed(let reason): "The microphone could not start: \(reason)"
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
    /// Capture reached `maxUtteranceSeconds` (delivered on the main actor once).
    var onLimitReached: (@MainActor @Sendable () -> Void)? {
        get { stream.withLockUnchecked { $0.onLimitReached } }
        set { stream.withLockUnchecked { $0.onLimitReached = newValue } }
    }

    private let log: AppLog
    /// Every `AVAudioEngine` / CoreAudio call runs here, never on the main thread.
    private let engineQueue = DispatchQueue(label: "com.kmedved.afterword.dictation.capture", qos: .userInteractive)
    /// State shared with the audio thread.
    private let stream = OSAllocatedUnfairLock(uncheckedState: StreamState())

    // Engine state: `engineQueue` only.
    private var engine: AVAudioEngine?
    private var engineDeviceName: String?
    private var needsRebuild = false
    private var keepWarm = false
    private var preferBuiltInMicWithBluetooth = true
    private var listenersInstalled = false
    private var configurationObserver: NSObjectProtocol?
    private var deviceListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    #if DEBUG
    private var fixtureTimer: DispatchSourceTimer?
    private var fixtureSamples: [Float]?
    #endif

    init(log: AppLog) {
        self.log = log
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

    // MARK: - Configuration

    /// Keep the engine running between dictations.
    func setKeepWarm(_ keepWarm: Bool) {
        engineQueue.async { [self] in
            guard self.keepWarm != keepWarm else { return }
            self.keepWarm = keepWarm
            if keepWarm {
                startWarmEngineIfPossible()
            } else if !isStreaming {
                stopEngineKeepingPrepared()
            }
        }
    }

    func setPreferBuiltInMicWithBluetooth(_ prefer: Bool) {
        engineQueue.async { [self] in
            guard preferBuiltInMicWithBluetooth != prefer else { return }
            preferBuiltInMicWithBluetooth = prefer
            routeDidChange(reason: "device preference changed")
        }
    }

    /// Builds and prepares the engine ahead of the first press (no microphone use yet unless
    /// keepWarm). Safe to call repeatedly.
    func prepare() {
        engineQueue.async { [self] in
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
        let token = stream.withLockUnchecked { state -> Int in
            state.beginToken += 1
            return state.beginToken
        }
        #if DEBUG
        if let fixturePath = ProcessInfo.processInfo.environment["AFTERWORD_DICTATION_FIXTURE"], !fixturePath.isEmpty {
            try await beginFixture(path: fixturePath, sink: sink, token: token)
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
                    try startStreaming(sink: sink, token: token)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// While muted, captured audio is dropped (the utterance continues on unmute).
    func setMuted(_ muted: Bool) {
        stream.withLockUnchecked { state in
            state.muted = muted
            // Quiet tracking restarts after a mute so the tail never judges muted time.
            state.samplesSinceSpeech = 0
            state.frameCarryCount = 0
        }
    }

    /// Adaptive tail, capped at `tailMs`: stops at once if the last ~100 ms are already below the
    /// speech threshold, otherwise keeps capturing until ~120 ms of quiet or the cap. Then stops
    /// streaming (and stops the engine unless keepWarm).
    func finish(tailMs: Int) async -> MacDictationCaptureSummary {
        // The cap counts from release.
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(min(max(tailMs, 0), 2_000)))
        // A `begin` still queued behind CoreAudio work runs first, so its audio gets its tail.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            engineQueue.async { continuation.resume() }
        }
        let stopsNow = stream.withLockUnchecked { state -> Bool in
            state.stoppedToken = state.beginToken
            guard state.streaming else { return true }
            return state.muted || state.hitLimit || state.samplesSinceSpeech >= Self.quietToStopNowSamples
        }
        if !stopsNow {
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
                let done = stream.withLockUnchecked { state in
                    !state.streaming || state.muted || state.hitLimit
                        || state.samplesSinceSpeech >= Self.quietToEndTailSamples
                }
                if done { break }
            }
        }
        let summary = stream.withLockUnchecked { state -> MacDictationCaptureSummary in
            state.endStream()
            return state.summary
        }
        engineQueue.async { [self] in
            #if DEBUG
            stopFixture()
            #endif
            stopEngineUnlessWarm()
        }
        return summary
    }

    /// Stops streaming immediately and discards.
    func cancel() {
        stream.withLockUnchecked { state in
            state.stoppedToken = state.beginToken
            state.endStream()
        }
        engineQueue.async { [self] in
            #if DEBUG
            stopFixture()
            #endif
            stopEngineUnlessWarm()
        }
    }

    /// Tears the engine down (dictation disabled, app quitting).
    func shutdown() {
        cancel()
        engineQueue.async { [self] in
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
    /// ~200 ms pre-roll kept while warm.
    fileprivate static let prerollSamples = 3_200
    /// Level callbacks every 50 ms (~20 Hz).
    fileprivate static let levelWindowSamples = 800

    private var isStreaming: Bool {
        stream.withLockUnchecked { $0.streaming }
    }

    // MARK: - Engine (engineQueue)

    private func startStreaming(sink: any MacDictationSampleSink, token: Int) throws {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        installListenersIfNeeded()
        if engine == nil || (needsRebuild && !isStreaming) {
            try rebuildEngine()
        }
        guard let engine else { throw CaptureError.noInputDevice }
        let wasRunning = engine.isRunning
        let deviceName = engineDeviceName
        let accepted = stream.withLockUnchecked { state -> Bool in
            // A finish/cancel that arrived while this begin waited means there's nothing to start.
            guard state.stoppedToken < token else { return false }
            state.startStream(sink: sink, deviceName: deviceName, withPreroll: wasRunning)
            return true
        }
        guard accepted else {
            stopEngineUnlessWarm()
            return
        }
        guard !wasRunning else { return }
        let start = ContinuousClock.now
        do {
            try engine.start()
        } catch {
            stream.withLockUnchecked { $0.endStream() }
            needsRebuild = true
            throw CaptureError.engineFailed(error.localizedDescription)
        }
        log.info("Dictation microphone started in \(Int((ContinuousClock.now - start) / .milliseconds(1))) ms")
    }

    private func rebuildEngine() throws {
        dispatchPrecondition(condition: .onQueue(engineQueue))
        tearDownEngine()
        guard Self.defaultDevice(kAudioHardwarePropertyDefaultInputDevice) != nil else {
            throw CaptureError.noInputDevice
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
        // ~20 ms buffers. `format: nil` taps whatever format the bus really has (it can lag a
        // device switch), and the converter follows each buffer's format, so a mismatch never
        // raises.
        let bufferSize = AVAudioFrameCount(max(256, (format.sampleRate * 0.02).rounded()))
        MacDictationAudioCapture.installTap(on: input, bufferSize: bufferSize, converter: MacDictationTapConverter(), capture: self)
        engine.prepare()

        self.engine = engine
        engineDeviceName = deviceID.flatMap(Self.deviceName)
        needsRebuild = false
        stream.withLockUnchecked { $0.clearPreroll() }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.engineQueue.async { self.engineConfigurationChanged() }
        }
        log.info("Dictation microphone prepared (\(Int(format.sampleRate)) Hz, \(format.channelCount) ch)")
    }

    /// Installed from a nonisolated static so the tap block never inherits actor isolation.
    private static func installTap(
        on input: AVAudioInputNode,
        bufferSize: AVAudioFrameCount,
        converter: MacDictationTapConverter,
        capture: MacDictationAudioCapture
    ) {
        input.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { [weak capture] buffer, _ in
            guard let capture else { return }
            converter.convert(buffer) { samples in
                capture.process(samples)
            }
        }
    }

    private func tearDownEngine() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        engineDeviceName = nil
        stream.withLockUnchecked { $0.clearPreroll() }
    }

    private func startWarmEngineIfPossible() {
        guard keepWarm, Self.authorizationStatus == .authorized else { return }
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

    private func stopEngineUnlessWarm() {
        guard !isStreaming else { return }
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
        engine.stop()
        engine.prepare()
        stream.withLockUnchecked { $0.clearPreroll() }
    }

    private func engineConfigurationChanged() {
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
        needsRebuild = true
        routeDidChange(reason: "engine configuration changed")
    }

    /// Default input/output changed (or the preference did): rebuild now when idle, else after.
    private func routeDidChange(reason: String) {
        dispatchPrecondition(condition: .onQueue(engineQueue))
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
                self?.routeDidChange(reason: selector == kAudioHardwarePropertyDefaultInputDevice
                    ? "default input changed" : "default output changed")
            }
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, engineQueue, block)
            if status == noErr {
                deviceListeners.append((address, block))
            }
        }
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

    // MARK: - DEBUG fixture

    #if DEBUG
    private func beginFixture(path: String, sink: any MacDictationSampleSink, token: Int) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            engineQueue.async { [self] in
                do {
                    let samples: [Float]
                    if let cached = fixtureSamples {
                        samples = cached
                    } else {
                        samples = try MacDictationAudioFile.read16kMono(URL(fileURLWithPath: path))
                        fixtureSamples = samples
                    }
                    let accepted = stream.withLockUnchecked { state -> Bool in
                        guard state.stoppedToken < token else { return false }
                        state.startStream(sink: sink, deviceName: "Fixture", withPreroll: false)
                        return true
                    }
                    if accepted {
                        startFixtureTimer(samples)
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: CaptureError.engineFailed("Fixture: \(error.localizedDescription)"))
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

// MARK: - Stream state (guarded by the capture's lock)

private struct StreamState {
    var onLevel: (@MainActor @Sendable (Float) -> Void)?
    var onInterruption: (@MainActor @Sendable (String) -> Void)?
    var onLimitReached: (@MainActor @Sendable () -> Void)?

    var streaming = false
    var sink: (any MacDictationSampleSink)?
    var muted = false
    /// Incremented by each `begin`; `stoppedToken` catches finish/cancel racing a queued begin.
    var beginToken = 0
    var stoppedToken = 0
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

    // Pre-roll ring (only filled while warm and idle).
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

    mutating func startStream(sink: any MacDictationSampleSink, deviceName: String?, withPreroll: Bool) {
        self.sink = sink
        self.deviceName = deviceName
        streaming = true
        muted = false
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
        streaming = false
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
