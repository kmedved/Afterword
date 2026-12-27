#if os(macOS)
import AfterwordCore
import AVFoundation
import CoreAudio
import Foundation
import os

/// Receives one dictation's audio as it is captured: 16 kHz mono Float32, already muted-gated.
/// Called on the audio thread; implementations must not block.
protocol MacDictationSampleSink: AnyObject, Sendable {
    func append(_ samples: [Float])
}

/// What a finished capture looked like (the audio itself went to the sink).
struct MacDictationCaptureSummary: Sendable, Equatable {
    /// Audio delivered to the sink (excludes muted time).
    var durationMs = 0
    var peakLevel: Float = 0
    /// The input device used ("MacBook Pro Microphone").
    var deviceName: String?
    /// The microphone ran for half a second or more and nothing arrived from it.
    var sentNoAudio = false
}

/// The push-to-talk microphone: one input device, opened directly and streamed to the current
/// dictation's sink as 16 kHz mono. Dictation audio is never written to disk and never touches
/// `AudioCaptureService` (the crash-safe recordings path).
///
/// - Start-on-press by default: the microphone is opened ahead of time and started by `start` on a
///   private serial queue (never the main thread). With `keepWarm`, it keeps running between
///   dictations; nothing is kept while idle except a ~200 ms in-memory ring that is continuously
///   overwritten and prepended to the next dictation so its first syllable isn't clipped.
/// - Every `start` returns the `Start` its stream is finished by: `finish` ends only that stream
///   (and any older one), `cancel(ifSink:)` only its own sink's, started or still queued. A new
///   `start` ends the previous dictation's tail and keeps the microphone running, so its first
///   audio arrives through the pre-roll ring, not a cold start.
/// - `shutdown()` fences the hardware: until `prepare()` is called again, nothing (a late
///   cancel or finish, a route change, `setKeepWarm`) opens or starts the microphone.
/// - Which microphone: see `microphones()`. It is chosen again, once per burst, when the default
///   input or the device list changes (CBT-88). One that is unplugged mid-dictation is reported
///   through `onInterruption`; one that changes its sample rate is reopened and recording goes on
///   (up to `maxRateReopens` times).
/// - DEBUG only: with `AFTERWORD_DICTATION_FIXTURE=/path/to/audio` set, `start` streams that file
///   (16 kHz mono, real-time paced, then silence) instead of the microphone, for automated tests,
///   and the microphone hardware is never opened or started (not even with Keep Warm).
final class MacDictationAudioCapture: @unchecked Sendable {
    enum CaptureError: LocalizedError, Equatable {
        case noInputDevice
        case microphoneFailed(String)
        /// `start` after `shutdown()` without a new `prepare()`.
        case dictationOff

        var errorDescription: String? {
            switch self {
            case .noInputDevice: "No microphone is available"
            case .microphoneFailed(let reason): "The microphone could not start: \(reason)"
            case .dictationOff: "Dictation is turned off"
            }
        }
    }

    /// One `start`: what its stream is finished by.
    struct Start: Sendable {
        fileprivate let token: Int
        /// nil once the microphone runs, else why it couldn't start.
        let problem: Task<String?, Never>
    }

    /// ~20×/s with a 0...1 level while capturing (delivered on the main actor).
    var onLevel: (@MainActor @Sendable (Float) -> Void)? {
        get { stream.withLockUnchecked { $0.onLevel } }
        set { stream.withLockUnchecked { $0.onLevel = newValue } }
    }
    /// The microphone went away mid-capture (delivered on the main actor).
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
    /// The microphone in use changed or was resolved: `(deviceName, isBluetooth)` on the main actor.
    var onDeviceChange: (@MainActor @Sendable (String?, Bool) -> Void)? {
        get { stream.withLockUnchecked { $0.onDeviceChange } }
        set { stream.withLockUnchecked { $0.onDeviceChange = newValue } }
    }

    private let log: AppLog
    /// Every CoreAudio call runs here, never on the main thread.
    private let engineQueue = DispatchQueue(label: "com.kmedved.afterword.dictation.capture", qos: .userInteractive)
    /// State shared with the audio thread.
    private let stream = OSAllocatedUnfairLock(uncheckedState: StreamState())

    // `engineQueue` only.
    private var microphone: MacDictationMicrophone?
    private var needsReopen = false
    private var keepWarm = false
    /// The `StreamState.shutdownGeneration` the last `prepare()` saw. The hardware may be used
    /// only while they match: `shutdown()` bumps the generation synchronously, so even work already
    /// queued when Dictation was turned off (a late cancel or finish, a route change) can't open
    /// or start the microphone; only a later `prepare()` re-arms it.
    private var armedGeneration = 0
    private var bufferLogged = false
    /// On the system (default input, device list) while armed, and on the open microphone.
    private var systemListeners: [AudioPropertyListener] = []
    private var microphoneListeners: [AudioPropertyListener] = []
    /// A burst of device changes (AirPods connecting makes several) reopens once, this long after
    /// the last one (CBT-88).
    private static let routeChangeSettle: DispatchTimeInterval = .milliseconds(500)
    private var routeChangeGeneration = 0
    /// Rate changes this dictation has reopened its microphone for.
    private var rateReopens = 0
    private static let maxRateReopens = 3
    #if DEBUG
    /// `AFTERWORD_DICTATION_FIXTURE`, read once: when set, the microphone is never touched.
    private let fixtureURL = ProcessInfo.processInfo.environment["AFTERWORD_DICTATION_FIXTURE"]
        .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
    private var fixtureTimer: DispatchSourceTimer?
    private var fixtureSamples: [Float]?
    #endif

    init(log: AppLog) {
        self.log = log
    }

    /// `shutdown()` was called after the last `prepare()`.
    private var isShutDown: Bool {
        stream.withLockUnchecked { $0.shutdownGeneration } != armedGeneration
    }

    /// The DEBUG fixture replaces the microphone (selected before any warm-up).
    private var usesFixture: Bool {
        #if DEBUG
        fixtureURL != nil
        #else
        false
        #endif
    }

    // MARK: - Configuration

    /// Keep the microphone running between dictations. After `shutdown()` this only records the
    /// choice; the next `prepare()` applies it.
    func setKeepWarm(_ keepWarm: Bool) {
        engineQueue.async { [self] in
            guard self.keepWarm != keepWarm else { return }
            self.keepWarm = keepWarm
            if keepWarm {
                startWarmMicrophone()
            } else {
                stopMicrophoneIfIdle()
            }
        }
    }

    /// Publishes the microphone in use to `onDeviceChange`, so Settings and the HUD are current
    /// even before the first capture.
    func refreshActiveDeviceInfo() {
        engineQueue.async { [self] in publishMicrophone() }
    }

    /// Opens the microphone ahead of the first press (it isn't running yet unless keepWarm). Safe
    /// to call repeatedly. The owner's explicit re-arm after `shutdown()`.
    func prepare() {
        let generation = stream.withLockUnchecked { $0.shutdownGeneration }
        engineQueue.async { [self] in
            armedGeneration = max(armedGeneration, generation)
            // A `shutdown()` after this call wins.
            guard !isShutDown, !usesFixture else { return }
            listenForDevices()
            if microphone == nil || needsReopen, !isCapturing { reopen(reason: "prepared") }
            startWarmMicrophone()
        }
    }

    // MARK: - Capture

    /// Queues a stream to `sink` and returns at once; the microphone starts on its own queue. The
    /// caller has checked the microphone permission. `muted` is set atomically with the stream's
    /// start (a Space held before the stream existed must not be lost), and a `setMuted` while the
    /// start is still queued changes it.
    func start(sink: any MacDictationSampleSink, muted: Bool = false) -> Start {
        let token = stream.withLockUnchecked { $0.queueStart(sink: sink, muted: muted) }
        let (outcomes, report) = AsyncStream<String?>.makeStream()
        engineQueue.async { [self] in
            do {
                try startStreaming(token: token)
                report.yield(nil)
            } catch {
                // Never leave a queued claim (or a microphone kept running for it) behind.
                stream.withLockUnchecked { $0.dropQueuedStart(token) }
                stopMicrophoneIfIdle()
                report.yield(error.localizedDescription)
            }
        }
        return Start(token: token, problem: Task {
            for await problem in outcomes { return problem }
            return nil
        })
    }

    /// `start` for a caller with one stream at a time (the latency bench).
    func begin(sink: any MacDictationSampleSink) async throws {
        if let problem = await start(sink: sink).problem.value { throw CaptureError.microphoneFailed(problem) }
    }

    /// Cancels only if the current (or queued) stream belongs to `sink` (identity); a newer
    /// dictation's stream is never touched.
    func cancel(ifSink sink: any MacDictationSampleSink) {
        stream.withLockUnchecked { state in
            state.queued.removeAll { $0.sink === sink }
            if state.streaming, state.sink === sink { state.endStream() }
        }
        engineQueue.async { [self] in stopMicrophoneIfIdle() }
    }

    /// While muted, captured audio is dropped (the utterance continues on unmute). Applies to the
    /// newest dictation: a start still queued starts in this state.
    func setMuted(_ muted: Bool) {
        stream.withLockUnchecked { state in
            if let newest = state.queued.indices.last {
                state.queued[newest].muted = muted
                return
            }
            state.muted = muted
            // Quiet tracking restarts after a mute so the tail never judges muted time.
            state.room.restart()
        }
    }

    /// Ends the stream `start` began (nil: the newest one) after an adaptive tail, capped at
    /// `tailMs` from the call. First lets the audio captured up to the call (the release) arrive,
    /// then stops at once if its last ~100 ms are below the speech threshold, otherwise keeps
    /// capturing until ~120 ms of quiet relative to this recording's noise floor or the cap.
    func finish(_ start: Start? = nil, tailMs: Int) async -> MacDictationCaptureSummary {
        let released = mach_absolute_time()
        let cap = min(max(tailMs, 0), 2_000)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(cap))
        let token = start?.token ?? stream.withLockUnchecked { $0.lastToken }
        // A start still queued behind CoreAudio work runs first, so its audio gets its tail.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            engineQueue.async { continuation.resume() }
        }
        let hasTail = stream.withLockUnchecked { state -> Bool in
            state.stoppedToken = max(state.stoppedToken, token)
            state.queued.removeAll { $0.token <= token }
            if state.streaming, state.streamToken == token { state.tailing = true }
            return state.tailing && state.streamToken == token
        }
        if hasTail {
            await recordTail(
                token: token,
                released: released,
                capped: released &+ AVAudioTime.hostTime(forSeconds: Double(cap) / 1_000),
                deadline: deadline
            )
        }
        let summary = stream.withLockUnchecked { state -> MacDictationCaptureSummary in
            if state.streaming, state.streamToken <= token { state.endStream() }
            return state.summary(of: token)
        }
        engineQueue.async { [self] in
            // A microphone that sends nothing is opened afresh for the next dictation.
            if summary.sentNoAudio { needsReopen = true }
            stopMicrophoneIfIdle()
            logBufferOnce()
        }
        return summary
    }

    /// Lets the hardware go (dictation disabled, app quitting) and clears Keep Warm. Until
    /// `prepare()` is called again nothing opens or starts the microphone, and `start` fails.
    func shutdown() {
        stream.withLockUnchecked { state in
            state.shutdownGeneration += 1
            state.stoppedToken = state.lastToken
            state.queued.removeAll()
            state.endStream()
        }
        engineQueue.async { [self] in
            keepWarm = false
            stopFixture()
            systemListeners = []
            closeMicrophone()
            needsReopen = false
        }
    }

    var isCapturing: Bool { stream.withLockUnchecked { $0.streaming } }

    /// Asks another process, about 4 ms every time.
    static var authorizationStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    // MARK: - Tail

    static let sampleRate: Double = 16_000
    /// Last ~100 ms below the speech threshold at release: stop at once.
    private static let quietToStopNowSamples = 1_600
    /// ~120 ms of quiet ends the adaptive tail.
    private static let quietToEndTailSamples = 1_920
    /// ~200 ms pre-roll kept while warm (and between a cut tail and the next start).
    fileprivate static let prerollSamples = 3_200
    /// Level callbacks every 50 ms (~20 Hz).
    fileprivate static let levelWindowSamples = 800

    /// How long a captured instant may take to arrive: one buffer plus delivery slack.
    private var maxDrain: Duration {
        let bufferMs = stream.withLockUnchecked { $0.bufferMs } ?? 100
        return .milliseconds(Int(min(max(bufferMs + 40, 40), 160).rounded()))
    }

    private func recordTail(token: Int, released: UInt64, capped: UInt64, deadline: ContinuousClock.Instant) async {
        let releaseDrained = ContinuousClock.now.advanced(by: maxDrain)
        let tailDrained = deadline.advanced(by: maxDrain)
        // Buffers arrive whole and after the fact: until the one holding the release is here, a
        // final syllable in it would be judged by the quiet before it.
        var hasRelease = false
        while !Task.isCancelled {
            let now = ContinuousClock.now
            let isDone = stream.withLockUnchecked { state -> Bool in
                guard state.isRecordingTail(of: token) else { return true }
                if !hasRelease {
                    guard state.capturedThrough >= released || now >= releaseDrained else { return false }
                    hasRelease = true
                    if state.room.samplesSinceSpeech >= Self.quietToStopNowSamples { return true }
                }
                if state.room.samplesSinceSpeech >= Self.quietToEndTailSamples { return true }
                return now >= deadline && (state.capturedThrough >= capped || now >= tailDrained)
            }
            if isDone { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    // MARK: - Microphone (engineQueue)

    private func startStreaming(token: Int) throws {
        guard !isShutDown else { throw CaptureError.dictationOff }
        // Cancelled or superseded while queued: don't touch the hardware for it.
        guard stream.withLockUnchecked({ $0.canStart(token) }) else { return stopMicrophoneIfIdle() }
        #if DEBUG
        if let fixtureURL { return try startFixture(fixtureURL, token: token) }
        #endif
        listenForDevices()
        let opensNow = microphone == nil || (needsReopen && !isCapturing)
        if opensNow { try openMicrophone() }
        guard let microphone else { throw CaptureError.noInputDevice }
        let wasRunning = microphone.isRunning
        guard stream.withLockUnchecked({
            $0.startStream(token, deviceName: microphone.name, withPreroll: wasRunning)
        }) else { return stopMicrophoneIfIdle() }
        rateReopens = 0
        guard !wasRunning else { return }
        let start = ContinuousClock.now
        do {
            do {
                try microphone.start()
            } catch where !opensNow {
                // Opened long ago, perhaps before the Mac slept: once more with a new one.
                try openMicrophone()
                try self.microphone?.start()
            }
        } catch {
            stream.withLockUnchecked { state in
                if state.streamToken == token { state.endStream() }
            }
            needsReopen = true
            throw error
        }
        log.info("Dictation microphone started in \(MacDictationTranscriber.milliseconds(ContinuousClock.now - start)) ms")
        logRoute(microphone)
    }

    /// Opens the best microphone that will open, without starting it.
    private func openMicrophone() throws {
        guard !isShutDown else { throw CaptureError.dictationOff }
        closeMicrophone()
        var failure: Error = CaptureError.noInputDevice
        for device in Self.microphones() {
            do {
                let opened = try MacDictationMicrophone(device: device) { [weak self] buffer, hostTime in
                    self?.receive(buffer, hostTime: hostTime)
                }
                microphone = opened
                microphoneListeners = [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate].map { property in
                    AudioPropertyListener(device.id, property, queue: engineQueue) { [weak self] in self?.devicesChanged() }
                }
                needsReopen = false
                bufferLogged = false
                stream.withLockUnchecked { $0.bufferMs = nil }
                log.info("Dictation microphone opened: \"\(opened.name ?? "unnamed")\" (\(Int(opened.format.sampleRate)) Hz, \(opened.format.channelCount) ch)")
                logRoute(opened)
                return publishMicrophone()
            } catch {
                failure = error
                log.warning("Dictation could not open \"\((try? device.name) ?? "a microphone")\": \(error.localizedDescription)")
            }
        }
        throw failure
    }

    private func closeMicrophone() {
        microphoneListeners = []
        microphone?.stop()
        microphone = nil
        stream.withLockUnchecked { $0.clearPreroll() }
    }

    private func startWarmMicrophone() {
        guard keepWarm, !isShutDown, let microphone, !microphone.isRunning else { return }
        do {
            stream.withLockUnchecked { $0.clearPreroll() }
            try microphone.start()
        } catch {
            needsReopen = true
            log.warning("Dictation microphone could not stay warm: \(error.localizedDescription)")
        }
    }

    /// Stops the microphone unless a stream or a queued start still needs it. Never starts
    /// anything after `shutdown()`.
    private func stopMicrophoneIfIdle() {
        guard !isShutDown, stream.withLockUnchecked({ !$0.streaming && $0.queued.isEmpty }) else { return }
        stopFixture()
        if needsReopen {
            reopen(reason: "after a dictation")
        } else if keepWarm {
            startWarmMicrophone()
        } else if let microphone, microphone.isRunning {
            microphone.stop()
            stream.withLockUnchecked { $0.clearPreroll() }
        }
    }

    private func reopen(reason: String) {
        guard !usesFixture, Self.authorizationStatus == .authorized else { return }
        do {
            try openMicrophone()
            startWarmMicrophone()
        } catch {
            needsReopen = true
            log.warning("Dictation has no microphone (\(reason)): \(error.localizedDescription)")
        }
    }

    // MARK: - Device changes (engineQueue)

    private func listenForDevices() {
        guard systemListeners.isEmpty else { return }
        systemListeners = [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices].map { property in
            AudioPropertyListener(AudioHardwareSystem.shared.id, property, queue: engineQueue) { [weak self] in self?.devicesChanged() }
        }
    }

    /// The default input, the device list, or the open microphone changed.
    private func devicesChanged() {
        guard !isShutDown, !usesFixture else { return }
        if let microphone {
            let device = microphone.device
            if (try? device.isAlive) != true {
                closeMicrophone()
                interrupt("The microphone was disconnected")
                needsReopen = true
            } else if let rate = try? device.nominalSampleRate, rate > 0, rate != microphone.deviceRate {
                // A headset switching profiles. The unit records at the rate it was opened with, so it
                // must be opened again. Opening it can change the rate once more (CBT-74), so only a
                // dictation under way does that here, a few times; otherwise the next press does.
                rateReopens += 1
                guard isCapturing, rateReopens <= Self.maxRateReopens else {
                    closeMicrophone()
                    interrupt("The microphone kept changing while dictating")
                    needsReopen = true
                    return publishMicrophone()
                }
                do {
                    try openMicrophone()
                    try self.microphone?.start()
                } catch {
                    interrupt("The microphone changed while dictating")
                    needsReopen = true
                }
            } else if Self.microphones().first?.id != device.id {
                needsReopen = true
            }
        }
        publishMicrophone()
        guard needsReopen else { return }
        // Once the burst settles; a press meanwhile opens it itself.
        routeChangeGeneration += 1
        let generation = routeChangeGeneration
        engineQueue.asyncAfter(deadline: .now() + Self.routeChangeSettle) { [weak self] in
            guard let self, routeChangeGeneration == generation, needsReopen, !isShutDown, !isCapturing else { return }
            reopen(reason: "devices changed")
        }
    }

    /// Ends a stream whose microphone is gone and says why; its audio so far is kept.
    private func interrupt(_ reason: String) {
        let callback = stream.withLockUnchecked { state -> (@MainActor @Sendable (String) -> Void)? in
            guard state.streaming else { return nil }
            state.endStream()
            return state.onInterruption
        }
        guard let callback else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { callback(reason) }
        }
    }

    /// The microphones to use, best first: normally the default input. When that is a Bluetooth
    /// headset, the built-in microphone, so Core Audio never wakes the headset's call profile; on a
    /// Mac without one (and whenever the default isn't USB), a USB microphone (CBT-80).
    private static func microphones() -> [AudioHardwareDevice] {
        let system = AudioHardwareSystem.shared
        guard let preferred = try? system.defaultInputDevice, preferred.id != kAudioObjectUnknown else { return [] }
        let devices = (try? system.devices) ?? []
        func first(_ transport: UInt32) -> AudioHardwareDevice? {
            devices.first { (try? $0.transportType) == transport && $0.hasInput }
        }
        let builtIn = preferred.isBluetooth ? first(kAudioDeviceTransportTypeBuiltIn) : nil
        let isUSB = (try? preferred.transportType) == kAudioDeviceTransportTypeUSB
        let better = builtIn ?? (isUSB ? nil : first(kAudioDeviceTransportTypeUSB))
        return [better, preferred].compactMap { $0 }
    }

    private func publishMicrophone() {
        guard let callback = stream.withLockUnchecked({ $0.onDeviceChange }) else { return }
        let device = microphone?.device ?? Self.microphones().first
        let (name, isBluetooth) = (device.flatMap { try? $0.name }, device?.isBluetooth ?? false)
        DispatchQueue.main.async {
            MainActor.assumeIsolated { callback(name, isBluetooth) }
        }
    }

    private func logRoute(_ microphone: MacDictationMicrophone) {
        let device = microphone.device
        log.info(AudioRouteDiagnostics(
            surface: "mac-ptt",
            deviceName: microphone.name,
            transport: device.transportName,
            hardwareSampleRate: try? device.nominalSampleRate,
            tapSampleRate: microphone.format.sampleRate,
            tapChannels: Int(microphone.format.channelCount),
            inputLatencyMs: device.inputLatencyMs,
            ioBufferMs: stream.withLockUnchecked { $0.bufferMs },
            preferBuiltInWithBluetooth: true
        ).logLine)
    }

    private func logBufferOnce() {
        guard !bufferLogged, let bufferMs = stream.withLockUnchecked({ $0.bufferMs }) else { return }
        bufferLogged = true
        log.info("Dictation microphone delivers \(String(format: "%.1f", bufferMs)) ms buffers")
    }

    // MARK: - Audio thread

    /// One 16 kHz mono buffer from the microphone; `hostTime` is its first sample's, when known.
    private func receive(_ buffer: AVAudioPCMBuffer, hostTime: UInt64?) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        let length = AVAudioTime.hostTime(forSeconds: Double(samples.count) / Self.sampleRate)
        process(samples, through: hostTime.map { $0 &+ length } ?? mach_absolute_time())
    }

    /// `through`: host time just past the last sample, what the tail waits for.
    private func process(_ samples: UnsafeBufferPointer<Float>, through: UInt64) {
        guard !samples.isEmpty else { return }
        let (levels, onLevel, onLimitReached) = stream.withLockUnchecked { state in
            let (levels, reachedLimit) = state.process(samples)
            state.capturedThrough = max(state.capturedThrough, through)
            state.bufferMs = Double(samples.count) / Self.sampleRate * 1_000
            return (levels, state.onLevel, reachedLimit ? state.onLimitReached : nil)
        }
        guard !levels.isEmpty || onLimitReached != nil else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                for level in levels { onLevel?(level) }
                onLimitReached?()
            }
        }
    }

    // MARK: - DEBUG fixture

    private func stopFixture() {
        #if DEBUG
        fixtureTimer?.cancel()
        fixtureTimer = nil
        #endif
    }

    #if DEBUG
    /// Real-time paced: every 20 ms delivers what the wall clock says is due, then silence.
    private func startFixture(_ url: URL, token: Int) throws {
        let samples: [Float]
        do {
            samples = try fixtureSamples ?? Audio16kReader.load(url)
        } catch {
            throw CaptureError.microphoneFailed("Fixture: \(error.localizedDescription)")
        }
        fixtureSamples = samples
        guard stream.withLockUnchecked({ $0.startStream(token, deviceName: "Fixture", withPreroll: false) }) else { return }
        stopFixture()
        let timer = DispatchSource.makeTimerSource(queue: engineQueue)
        let start = ContinuousClock.now
        var delivered = 0
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            let due = Int((ContinuousClock.now - start) / .seconds(1) * Self.sampleRate)
            guard let self, due > delivered else { return }
            var chunk = Array(samples[min(delivered, samples.count)..<min(due, samples.count)])
            chunk += [Float](repeating: 0, count: due - delivered - chunk.count)
            delivered = due
            chunk.withUnsafeBufferPointer { self.process($0, through: mach_absolute_time()) }
        }
        fixtureTimer = timer
        timer.resume()
    }
    #endif
}

// MARK: - CoreAudio

extension AudioHardwareDevice {
    var hasInput: Bool { (try? streams.contains { try $0.direction == .input }) ?? false }

    var isBluetooth: Bool {
        let transport = try? transportType
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    var transportName: String {
        guard let transport = try? transportType else { return "unknown" }
        return switch transport {
        case kAudioDeviceTransportTypeBuiltIn: "builtIn"
        case kAudioDeviceTransportTypeBluetooth: "bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: "bluetoothLE"
        case kAudioDeviceTransportTypeUSB: "usb"
        case kAudioDeviceTransportTypeAggregate: "aggregate"
        case kAudioDeviceTransportTypeVirtual: "virtual"
        case kAudioDeviceTransportTypeAirPlay: "airPlay"
        case kAudioDeviceTransportTypeDisplayPort: "displayPort"
        case kAudioDeviceTransportTypeHDMI: "hdmi"
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless: "continuity"
        default: String(format: "0x%08x", transport)
        }
    }

    var inputLatencyMs: Double? {
        guard let rate = try? nominalSampleRate, rate > 0 else { return nil }
        let frames = ((try? inputLatency) ?? 0) + ((try? inputSafetyOffset) ?? 0) + ((try? bufferFrameSize) ?? 0)
        return frames > 0 ? Double(frames) / rate * 1_000 : nil
    }
}

/// Calls `handler` on `queue` when a property of a CoreAudio object changes, until released.
final class AudioPropertyListener {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    init(
        _ object: AudioObjectID,
        _ property: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        queue: DispatchQueue,
        handler: @escaping () -> Void
    ) {
        self.object = object
        self.queue = queue
        address = AudioObjectPropertyAddress(
            mSelector: property,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        block = { _, _ in handler() }
        AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
    }

    deinit { AudioObjectRemovePropertyListenerBlock(object, &address, queue, block) }
}

/// One microphone opened by device through an input-only HAL unit (CBT-80), converted to 16 kHz
/// mono. `AVAudioEngine` always opens the default input first: on the Mac Studio, with AirPods as
/// the default, switching its input to the USB microphone flipped the AirPods to hands-free and
/// back, took 1.7 to 3 s, and kept the AirPods' 24 kHz format on the 48 kHz device, so it wouldn't
/// start (-10868). Its buffers are also 100 ms or longer; these are the device's own, about 10 ms.
/// Used on the capture's `engineQueue` only.
private final class MacDictationMicrophone: @unchecked Sendable {
    /// Called on the HAL I/O thread with each buffer and its first sample's host time, when known.
    typealias BufferHandler = @Sendable (AVAudioPCMBuffer, UInt64?) -> Void

    let device: AudioHardwareDevice
    let name: String?
    /// The device's sample rate when it was opened.
    let deviceRate: Double?
    /// What the device records in (its own rate, at most two channels).
    let format: AVAudioFormat
    private let unit: AudioUnit
    // The I/O thread's.
    private let buffer: AVAudioPCMBuffer
    private let converter: MacDictationStreamConverter
    private let onBuffer: BufferHandler

    init(device: AudioHardwareDevice, onBuffer: @escaping BufferHandler) throws {
        let (unit, format) = try Self.openInputUnit(device: device.id)
        var maxFrames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &size)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(maxFrames, 8_192)),
              let converter = MacDictationStreamConverter(from: format, to: MacDictationAudioFile.format) else {
            AudioComponentInstanceDispose(unit)
            throw MacDictationAudioCapture.CaptureError.microphoneFailed("could not set up the capture buffer")
        }
        self.device = device
        name = try? device.name
        deviceRate = try? device.nominalSampleRate
        self.unit = unit
        self.format = format
        self.buffer = buffer
        self.converter = converter
        self.onBuffer = onBuffer
        // From here a throw runs `deinit`, which disposes the unit.
        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, timeStamp, _, frames, _ in
                Unmanaged<MacDictationMicrophone>.fromOpaque(refCon).takeUnretainedValue()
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
        stop()
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    var isRunning: Bool {
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &size) == noErr
            && running != 0
    }

    /// Only while stopped: the I/O thread uses the converter.
    func start() throws {
        converter.reset()
        try Self.check(AudioOutputUnitStart(unit), "start the microphone")
    }

    /// Returns once the I/O thread is out of the callback; the unit stays ready to start fast.
    func stop() {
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
        if let converted = converter.convert(buffer) {
            onBuffer(converted, stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : nil)
        }
        return noErr
    }

    /// An initialized-ready HAL unit with input on `device` and no output, delivering Float32
    /// non-interleaved at the device's own rate, from its first two channels at most (the
    /// converter mixes a pair down; it has no rule for more).
    private static func openInputUnit(device: AudioDeviceID) throws -> (AudioUnit, AVAudioFormat) {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        var created: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &created) == noErr, let unit = created else {
            throw MacDictationAudioCapture.CaptureError.microphoneFailed("no HAL audio unit")
        }
        func set(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement, to value: some Any, _ step: String) throws {
            try withUnsafeBytes(of: value) {
                try check(AudioUnitSetProperty(unit, property, scope, element, $0.baseAddress, UInt32($0.count)), step)
            }
        }
        do {
            try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, to: UInt32(1), "enable input")
            try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, to: UInt32(0), "disable output")
            try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, to: device, "select the microphone")
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size), "read the microphone format")
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0,
                  let format = AVAudioFormat(
                      commonFormat: .pcmFormatFloat32,
                      sampleRate: hardware.mSampleRate,
                      channels: min(hardware.mChannelsPerFrame, 2),
                      interleaved: false
                  ) else {
                throw MacDictationAudioCapture.CaptureError.noInputDevice
            }
            try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, to: format.streamDescription.pointee, "set the capture format")
            return (unit, format)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    private static func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else {
            throw MacDictationAudioCapture.CaptureError.microphoneFailed("could not \(step) (\(status))")
        }
    }
}

// MARK: - Stream state (guarded by the capture's lock)

private struct StreamState {
    /// A `start` waiting for the engine queue.
    struct QueuedStart {
        var token: Int
        var sink: any MacDictationSampleSink
        var muted: Bool
    }

    var onLevel: (@MainActor @Sendable (Float) -> Void)?
    var onInterruption: (@MainActor @Sendable (String) -> Void)?
    var onLimitReached: (@MainActor @Sendable () -> Void)?
    var onDeviceChange: (@MainActor @Sendable (String?, Bool) -> Void)?

    var streaming = false
    var sink: (any MacDictationSampleSink)?
    var muted = false
    /// Each `start` takes the next token. `streamToken` is the start whose stream is (or last
    /// was) current; starts at or below `stoppedToken` were covered by a finish or shutdown.
    var lastToken = 0
    var streamToken = 0
    var stoppedToken = 0
    /// Bumped by every `shutdown()` (see `MacDictationAudioCapture.armedGeneration`).
    var shutdownGeneration = 0
    /// Starts still waiting (newest last).
    var queued: [QueuedStart] = []
    /// A finish is recording this stream's tail.
    var tailing = false
    /// The previous stream's summary once it ended (the next stream resets the live fields).
    var endedSummary: (token: Int, summary: MacDictationCaptureSummary)?
    /// Host time just past the last sample `process` has seen (the tail waits on it).
    var capturedThrough: UInt64 = 0
    /// Duration of the last delivered buffer.
    var bufferMs: Double?
    var prerollPending = false

    // This dictation.
    var startedAt = ContinuousClock.now
    var hasAudio = false
    var deliveredSamples = 0
    var peakLevel: Float = 0
    var hitLimit = false
    var deviceName: String?
    /// The room's noise floor and how long it has been quiet, for the release tail.
    var room = DictationRoomLevel()

    // Level metering.
    var levelSumSquares: Float = 0
    var levelCount = 0

    // Pre-roll ring (filled whenever the microphone runs without a stream).
    var preroll = [Float](repeating: 0, count: MacDictationAudioCapture.prerollSamples)
    var prerollWrite = 0
    var prerollFilled = 0

    static let maxSamples = Int(MacDictationPreferences.maxUtteranceSeconds * MacDictationAudioCapture.sampleRate)

    /// The summary of the stream `token`'s start began (an empty one if it never did).
    func summary(of token: Int) -> MacDictationCaptureSummary {
        if streaming, streamToken == token { return summary }
        if let ended = endedSummary, ended.token == token { return ended.summary }
        return MacDictationCaptureSummary()
    }

    private var summary: MacDictationCaptureSummary {
        MacDictationCaptureSummary(
            durationMs: Int((Double(deliveredSamples) / MacDictationAudioCapture.sampleRate * 1_000).rounded()),
            peakLevel: peakLevel,
            deviceName: deviceName,
            sentNoAudio: !hasAudio && .now - startedAt >= .milliseconds(500)
        )
    }

    /// Queues a start, and ends the previous dictation's tail so this one's first words never go
    /// to the previous sink.
    mutating func queueStart(sink: any MacDictationSampleSink, muted: Bool) -> Int {
        if streaming, tailing { endStream() }
        lastToken += 1
        queued.append(QueuedStart(token: lastToken, sink: sink, muted: muted))
        return lastToken
    }

    mutating func dropQueuedStart(_ token: Int) {
        queued.removeAll { $0.token == token }
    }

    func canStart(_ token: Int) -> Bool {
        token > stoppedToken && token > streamToken && queued.contains { $0.token == token }
    }

    /// Makes `token`'s start the current stream. False if a finish or cancel came first.
    mutating func startStream(_ token: Int, deviceName: String?, withPreroll: Bool) -> Bool {
        guard canStart(token), let entry = queued.first(where: { $0.token == token }) else { return false }
        dropQueuedStart(token)
        if streaming { endStream() }
        sink = entry.sink
        muted = entry.muted
        streamToken = token
        self.deviceName = deviceName
        streaming = true
        prerollPending = withPreroll
        startedAt = .now
        hasAudio = false
        deliveredSamples = 0
        peakLevel = 0
        hitLimit = false
        room.restart()
        levelSumSquares = 0
        levelCount = 0
        return true
    }

    mutating func endStream() {
        if streaming { endedSummary = (streamToken, summary) }
        streaming = false
        tailing = false
        sink = nil
        prerollPending = false
        muted = false
        clearPreroll()
    }

    /// A newer dictation, a mute, the length limit, or a lost microphone ends a tail at once.
    func isRecordingTail(of token: Int) -> Bool {
        streaming && streamToken == token && !muted && !hitLimit && lastToken == token
    }

    mutating func clearPreroll() {
        prerollWrite = 0
        prerollFilled = 0
    }

    /// Delivers one chunk; returns the levels measured and whether it reached the length limit
    /// (once per stream: nothing more is delivered after it).
    mutating func process(_ samples: UnsafeBufferPointer<Float>) -> (levels: [Float], reachedLimit: Bool) {
        guard streaming, let sink else {
            writePreroll(samples)
            return ([], false)
        }
        hasAudio = true
        guard !hitLimit else { return ([], false) }
        var levels: [Float] = []
        if prerollPending {
            prerollPending = false
            if !muted, prerollFilled > 0 {
                let preroll = readPreroll()
                clearPreroll()
                deliver(preroll, to: sink, levels: &levels)
            }
        }
        if muted {
            levelCount += samples.count
            guard levelCount >= MacDictationAudioCapture.levelWindowSamples else { return ([], false) }
            (levelSumSquares, levelCount) = (0, 0)
            return ([0], false)
        }
        let chunk = Array(samples.prefix(max(0, Self.maxSamples - deliveredSamples)))
        if !chunk.isEmpty { deliver(chunk, to: sink, levels: &levels) }
        hitLimit = deliveredSamples >= Self.maxSamples
        return (levels, hitLimit)
    }

    private mutating func deliver(_ chunk: [Float], to sink: any MacDictationSampleSink, levels: inout [Float]) {
        sink.append(chunk)
        room.append(chunk)
        deliveredSamples += chunk.count
        for sample in chunk {
            levelSumSquares += sample * sample
            levelCount += 1
            if levelCount >= MacDictationAudioCapture.levelWindowSamples {
                // -60 dBFS → 0, 0 dBFS → 1.
                let dB = DictationRoomLevel.decibels(meanSquare: levelSumSquares / Float(levelCount))
                let level = min(max((dB + 60) / 60, 0), 1)
                levels.append(level)
                peakLevel = max(peakLevel, level)
                levelSumSquares = 0
                levelCount = 0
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
        room.append(samples)
    }

    private func readPreroll() -> [Float] {
        let capacity = preroll.count
        let start = (prerollWrite - prerollFilled + capacity) % capacity
        return (0..<prerollFilled).map { preroll[(start + $0) % capacity] }
    }
}

// MARK: - Conversion

/// Converts a stream of chunks from one format to another, keeping the resampler's state between
/// them. One thread at a time.
final class MacDictationStreamConverter: @unchecked Sendable {
    /// nil when the formats are the same.
    private let converter: AVAudioConverter?
    private let target: AVAudioFormat
    private let ratio: Double

    init?(from source: AVAudioFormat, to target: AVAudioFormat) {
        converter = source == target ? nil : AVAudioConverter(from: source, to: target)
        if converter == nil, source != target { return nil }
        converter?.downmix = true
        self.target = target
        ratio = target.sampleRate / max(1, source.sampleRate)
    }

    /// Forgets the audio still in the resampler, before a stream that doesn't continue the last one.
    func reset() { converter?.reset() }

    func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return input }
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var provided = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            defer { provided = true }
            outStatus.pointee = provided ? .noDataNow : .haveData
            return provided ? nil : input
        }
        guard error == nil, status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

enum MacDictationAudioFile {
    /// 16 kHz mono Float32: what every dictation engine takes, and what `Audio16kReader` reads files as.
    static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: MacDictationAudioCapture.sampleRate, channels: 1, interleaved: false
    )!
}
#endif
