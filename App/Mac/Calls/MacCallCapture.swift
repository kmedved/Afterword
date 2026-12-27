#if os(macOS)
import AVFoundation
import CoreAudio
import Foundation
import os
import Synchronization

/// A call's audio, both sides at once, as 2-channel buffers: left is Me (the microphone), right is everyone else
/// (what the Mac plays).
///
/// - The others come from a system-wide process tap that leaves out Afterword and the screen-sharing viewer
///   (`excludedBundleIDs`), so a call app that plays through a helper process can't be missed. It mutes nothing.
/// - Tap and microphone run in one private aggregate device. The microphone is its clock and the tap is
///   drift-compensated onto it, so each I/O cycle brings both sides sample-aligned.
/// - The microphone is the one the call app uses (`follow`), else the default input. When it changes, goes away or
///   changes its sample rate, the device is built again around the next one and `onGap` says how long that took. With
///   no microphone at all the output device is the clock, and Me is silent.
/// - Without the System Audio Recording permission macOS gives silence, not an error: `Levels.hasHeardOthers` stays
///   false.
final class MacCallCapture: @unchecked Sendable {
    struct Levels: Sendable, Equatable {
        /// 0...1, on `AudioCaptureService.currentLevel`'s scale.
        var me: Float = 0
        var others: Float = 0
        /// Whether anything but digital silence ever came from the others.
        var hasHeardOthers = false
    }

    enum CaptureError: LocalizedError {
        case noDevice
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case .noDevice: "No audio device is connected."
            case .unavailable(let what): "The Mac couldn't \(what)."
            }
        }
    }

    /// Never recorded: what Afterword plays, and the owner's screen-sharing viewer, which plays another Mac.
    private static let excludedBundleIDs = [Bundle.main.bundleIdentifier, "com.kmedved.darko-display.viewer"].compactMap { $0 }
    /// A headset changes over in several steps: look at the result, not at each of them.
    private static let settles: DispatchTimeInterval = .milliseconds(300)
    /// Tries to open, a second apart, before giving up: at first, and after a change of device.
    private static let maxOpens = 3
    private static let maxReopens = 5
    /// Longer than this between two I/O cycles is a gap.
    private static let gapSeconds = 0.1

    private struct State {
        var levels = Levels()
        /// The host time the last cycle ended, in seconds.
        var end: Double?
        /// Waiting for the first audio after a start or a change of device, until this passes.
        var settlesBy: ContinuousClock.Instant?
        var isRunning = false
        var hasFailed = false
    }

    private let log: AppLog
    private let onBuffer: @Sendable (AVAudioPCMBuffer) -> Void
    private let onGap: @Sendable (Double) -> Void
    private let onFailure: @Sendable (String) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let ioQueue = DispatchQueue(label: "com.kmedved.afterword.call-capture.io", qos: .userInteractive)

    // The rest is `control`'s.
    private let control = DispatchQueue(label: "com.kmedved.afterword.call-capture", qos: .userInitiated)
    private var microphoneUID: String?
    private var device: CallAudioDevice?
    private var systemListeners: [AudioPropertyListener] = []
    private var deviceListeners: [AudioPropertyListener] = []
    private var changes = 0
    private var isStopped = false

    /// `onBuffer` and `onGap` are called in the order the audio was heard. After `onFailure` nothing more comes.
    init(
        microphoneUID: String?,
        log: AppLog,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onGap: @escaping @Sendable (Double) -> Void,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.microphoneUID = microphoneUID
        self.log = log
        self.onBuffer = onBuffer
        self.onGap = onGap
        self.onFailure = onFailure
    }

    var levels: Levels { state.withLock { $0.levels } }
    var isRunning: Bool { state.withLock { $0.isRunning } }
    var isSettling: Bool { state.withLock { $0.settlesBy.map { $0 > .now } ?? false } }
    var hasFailed: Bool { state.withLock { $0.hasFailed } }

    /// Joining a call is also when a headset changes over, so a device that won't open is tried again.
    func start() async throws {
        for attempt in 1... {
            do {
                return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    control.async { [self] in continuation.resume(with: Result { try open() }) }
                }
            } catch {
                guard attempt < Self.maxOpens else { throw error }
                log.warning("Call capture couldn't start (\(attempt) of \(Self.maxOpens)): \(error.localizedDescription)")
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Returns once no more audio will come.
    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            control.async { [self] in
                isStopped = true
                systemListeners = []
                close()
                state.withLock { $0.isRunning = false }
                // Out of any cycle that was still being handed over.
                ioQueue.async { continuation.resume() }
            }
        }
    }

    func follow(microphoneUID: String?) {
        control.async { [self] in
            self.microphoneUID = microphoneUID
            devicesChanged()
        }
    }

    // MARK: - Devices (control)

    private func open() throws {
        close()
        state.withLock { $0.settlesBy = ContinuousClock.now + .seconds(10) }
        let opened = try CallAudioDevice(
            microphone: microphone(),
            excluding: Self.excludedBundleIDs,
            ioQueue: ioQueue,
            onLayoutMismatch: { [weak self] in
                guard let self else { return }
                self.control.async { self.devicesChanged() }
            }
        ) { [weak self] buffer, start, levels in
            self?.receive(buffer, from: start, levels: levels)
        }
        device = opened
        state.withLock { $0.isRunning = true }
        deviceListeners = [
            AudioPropertyListener(opened.clock.id, kAudioDevicePropertyDeviceIsAlive, queue: control) { [weak self] in self?.devicesChanged() },
            AudioPropertyListener(opened.clock.id, kAudioDevicePropertyNominalSampleRate, queue: control) { [weak self] in self?.devicesChanged() },
            AudioPropertyListener(opened.clock.id, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput, queue: control) { [weak self] in self?.devicesChanged() },
            AudioPropertyListener(opened.aggregateID, kAudioDevicePropertyStreamConfiguration, scope: kAudioObjectPropertyScopeInput, queue: control) { [weak self] in self?.devicesChanged() },
        ]
        if systemListeners.isEmpty {
            systemListeners = [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices].map { property in
                AudioPropertyListener(AudioHardwareSystem.shared.id, property, queue: control) { [weak self] in self?.devicesChanged() }
            }
        }
        log.info("Call capture: \(opened.summary)")
    }

    private func close() {
        deviceListeners = []
        device?.stop()
        device = nil
    }

    /// The microphone the call app uses, else the default input.
    private func microphone() -> AudioHardwareDevice? {
        let system = AudioHardwareSystem.shared
        return [microphoneUID.flatMap { try? system.device(forUID: $0) }, try? system.defaultInputDevice]
            .lazy.compactMap { $0?.recordableInput }.first
    }

    private func devicesChanged() {
        changes += 1
        let change = changes
        control.asyncAfter(deadline: .now() + Self.settles) { [weak self] in
            guard let self, change == changes, !isStopped, !hasFailed else { return }
            guard let device else { return } // already being opened again
            let isSame = device.isUsable && microphone()?.id == device.microphone?.id
            if !isSame { reopen(attempt: 1) }
        }
    }

    private func reopen(attempt: Int) {
        guard !isStopped else { return }
        do {
            try open()
        } catch {
            close()
            log.warning("Call capture couldn't reopen (\(attempt) of \(Self.maxReopens)): \(error.localizedDescription)")
            guard attempt < Self.maxReopens else {
                state.withLock {
                    $0.isRunning = false
                    $0.hasFailed = true
                }
                return onFailure(error.localizedDescription)
            }
            control.asyncAfter(deadline: .now() + 1) { [weak self] in self?.reopen(attempt: attempt + 1) }
        }
    }

    // MARK: - Audio (ioQueue)

    private func receive(_ buffer: AVAudioPCMBuffer, from start: Double?, levels: (me: Float, others: Float, hasOthers: Bool)) {
        let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
        let gap = state.withLock { state -> Double in
            state.settlesBy = nil
            state.levels.me = levels.me
            state.levels.others = levels.others
            if levels.hasOthers { state.levels.hasHeardOthers = true }
            guard let start else { return 0 }
            defer { state.end = start + seconds }
            return state.end.map { start - $0 } ?? 0
        }
        if gap > Self.gapSeconds {
            let log = self.log
            control.async { log.info(String(format: "Call capture: %.1f s without audio", gap)) }
            // A clock that jumped must not fill the disk.
            onGap(min(gap, 60))
        }
        onBuffer(buffer)
    }
}

/// Preallocated lock-free single-producer / single-consumer ring buffer carrying stereo folded audio from Core Audio's
/// real-time I/O callback onto `ioQueue` with zero allocations, zero locks, and zero filesystem I/O on the RT thread.
private final class CallAudioRingBuffer: @unchecked Sendable {
    private let slotCount: Int
    private let slotCapacity: Int
    private let leftStorage: UnsafeMutablePointer<Float>
    private let rightStorage: UnsafeMutablePointer<Float>
    private let frameCounts: UnsafeMutablePointer<Int>
    private let hostTimes: UnsafeMutablePointer<UInt64>
    private let chunkOffsets: UnsafeMutablePointer<Int>
    private let hasHostTimes: UnsafeMutablePointer<Bool>
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)
    private let layoutMismatch = Atomic<Bool>(false)
    private let layoutMismatchNotified = Atomic<Bool>(false)

    var hasLayoutMismatch: Bool { layoutMismatch.load(ordering: .acquiring) }

    /// Records a channel-layout mismatch on the real-time thread; returns `true` the first time only.
    func markLayoutMismatch() -> Bool {
        !layoutMismatch.exchange(true, ordering: .acquiringAndReleasing)
    }

    /// Consumes the one-shot notification on `ioQueue` so `devicesChanged()` is scheduled at most once per device.
    func consumeLayoutMismatchNotification() -> Bool {
        layoutMismatch.load(ordering: .acquiring) && !layoutMismatchNotified.exchange(true, ordering: .acquiringAndReleasing)
    }

    init(slotCount: Int = 32, slotCapacity: Int = 4_096) {
        self.slotCount = slotCount
        self.slotCapacity = slotCapacity
        leftStorage = .allocate(capacity: slotCount * slotCapacity)
        rightStorage = .allocate(capacity: slotCount * slotCapacity)
        frameCounts = .allocate(capacity: slotCount)
        hostTimes = .allocate(capacity: slotCount)
        chunkOffsets = .allocate(capacity: slotCount)
        hasHostTimes = .allocate(capacity: slotCount)
        leftStorage.initialize(repeating: 0, count: slotCount * slotCapacity)
        rightStorage.initialize(repeating: 0, count: slotCount * slotCapacity)
        frameCounts.initialize(repeating: 0, count: slotCount)
        hostTimes.initialize(repeating: 0, count: slotCount)
        chunkOffsets.initialize(repeating: 0, count: slotCount)
        hasHostTimes.initialize(repeating: false, count: slotCount)
    }

    deinit {
        leftStorage.deallocate()
        rightStorage.deallocate()
        frameCounts.deallocate()
        hostTimes.deallocate()
        chunkOffsets.deallocate()
        hasHostTimes.deallocate()
    }

    /// Real-time thread: folds `input` directly into preallocated stereo slots (chunking if a cycle exceeds `slotCapacity`).
    /// Returns `false` if the incoming channel count disagrees with `expectedTotalChannels` (layout changed mid-stream).
    func pushFromRT(
        _ input: UnsafePointer<AudioBufferList>,
        microphoneChannels: Int,
        expectedTotalChannels: Int,
        rawHostTime: UInt64?
    ) -> Bool {
        let streams = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        var totalChannels = 0
        var totalFrames = 0
        for stream in streams {
            let width = Int(stream.mNumberChannels)
            totalChannels += width
            let frames = Int(stream.mDataByteSize) / (MemoryLayout<Float>.size * max(1, width))
            if frames > totalFrames { totalFrames = frames }
        }
        guard totalChannels == expectedTotalChannels else { return false }
        guard totalFrames > 0 else { return true }

        let micScale = 1 / Float(max(1, microphoneChannels))
        let othersScale = 1 / Float(max(1, expectedTotalChannels - microphoneChannels))

        var offset = 0
        while offset < totalFrames {
            let chunk = min(slotCapacity, totalFrames - offset)
            let write = writeIndex.load(ordering: .relaxed)
            let read = readIndex.load(ordering: .acquiring)
            if write - read >= slotCount {
                // Consumer fell behind; drop remaining chunk rather than blocking Core Audio's RT thread.
                break
            }
            let slot = write % slotCount
            let base = slot * slotCapacity
            let outLeft = leftStorage.advanced(by: base)
            let outRight = rightStorage.advanced(by: base)
            for i in 0..<chunk {
                outLeft[i] = 0
                outRight[i] = 0
            }

            var firstChannel = 0
            for stream in streams {
                let width = Int(stream.mNumberChannels)
                defer { firstChannel += width }
                guard let samples = stream.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let streamFrames = Int(stream.mDataByteSize) / (MemoryLayout<Float>.size * max(1, width))
                let available = min(chunk, max(0, streamFrames - offset))
                guard available > 0 else { continue }
                for channel in 0..<width {
                    let isMe = firstChannel + channel < microphoneChannels
                    let dest = isMe ? outLeft : outRight
                    let scale = isMe ? micScale : othersScale
                    for i in 0..<available {
                        dest[i] += samples[(offset + i) * width + channel] * scale
                    }
                }
            }

            frameCounts[slot] = chunk
            if let rawHostTime {
                hostTimes[slot] = rawHostTime
                chunkOffsets[slot] = offset
                hasHostTimes[slot] = true
            } else {
                hasHostTimes[slot] = false
            }
            writeIndex.store(write + 1, ordering: .releasing)
            offset += chunk
        }
        return true
    }

    /// `ioQueue`: drains all queued stereo slots in order, allocating `AVAudioPCMBuffer` and computing levels off the RT thread.
    func drain(format: AVAudioFormat, into deliver: CallAudioDevice.CycleHandler) {
        while true {
            let read = readIndex.load(ordering: .relaxed)
            let write = writeIndex.load(ordering: .acquiring)
            guard read < write else { return }
            let slot = read % slotCount
            let count = frameCounts[slot]
            let hostSeconds: Double? = hasHostTimes[slot]
                ? AVAudioTime.seconds(forHostTime: hostTimes[slot]) + Double(chunkOffsets[slot]) / format.sampleRate
                : nil
            let base = slot * slotCapacity
            let srcLeft = leftStorage.advanced(by: base)
            let srcRight = rightStorage.advanced(by: base)

            if count > 0,
               let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
               let sides = buffer.floatChannelData {
                buffer.frameLength = AVAudioFrameCount(count)
                var mePower: Float = 0
                var othersPower: Float = 0
                let dstLeft = sides[0]
                let dstRight = sides[1]
                for i in 0..<count {
                    let l = srcLeft[i]
                    let r = srcRight[i]
                    dstLeft[i] = l
                    dstRight[i] = r
                    mePower += l * l
                    othersPower += r * r
                }
                mePower /= Float(count)
                othersPower /= Float(count)
                readIndex.store(read + 1, ordering: .releasing)
                func level(_ power: Float) -> Float { max(0, min(1, (10 * log10(max(power, 1e-12)) + 50) / 50)) }
                deliver(buffer, hostSeconds, (level(mePower), level(othersPower), othersPower > 0))
            } else {
                readIndex.store(read + 1, ordering: .releasing)
            }
        }
    }
}

/// The tap and the microphone in one private aggregate device, running until `stop` or release.
private final class CallAudioDevice {
    typealias CycleHandler = @Sendable (_ buffer: AVAudioPCMBuffer, _ hostSeconds: Double?, _ levels: (me: Float, others: Float, hasOthers: Bool)) -> Void

    let microphone: AudioHardwareDevice?
    /// The microphone, or the output device when there is none.
    let clock: AudioHardwareDevice
    let aggregateID: AudioObjectID
    let summary: String
    private let clockRate: Double
    private let expectedMicChannels: Int
    private let expectedTapChannels: Int
    private let ioQueue: DispatchQueue
    private let ring: CallAudioRingBuffer
    private let format: AVAudioFormat
    private let onCycle: CycleHandler
    private var signal: DispatchSourceUserDataAdd?
    private var tap: AudioHardwareTap?
    private var aggregate: AudioHardwareAggregateDevice?
    private var ioProc: AudioDeviceIOProcID?

    /// Whether it still records what it was opened for: a headset can change its sample rate or channel count under it.
    var isUsable: Bool {
        guard (try? clock.isAlive) == true,
              (try? clock.nominalSampleRate) == clockRate,
              (try? clock.inputChannels) == expectedMicChannels,
              let aggregate,
              (try? aggregate.inputChannels) == expectedMicChannels + expectedTapChannels else { return false }
        return !ring.hasLayoutMismatch
    }

    init(
        microphone: AudioHardwareDevice?,
        excluding bundleIDs: [String],
        ioQueue: DispatchQueue,
        onLayoutMismatch: @escaping @Sendable () -> Void,
        onCycle: @escaping CycleHandler
    ) throws {
        let system = AudioHardwareSystem.shared
        guard let clock = try microphone ?? system.defaultOutputDevice, clock.id != kAudioObjectUnknown else {
            throw MacCallCapture.CaptureError.noDevice
        }
        self.microphone = microphone
        self.clock = clock
        self.ioQueue = ioQueue
        self.onCycle = onCycle
        clockRate = try clock.nominalSampleRate

        var tap: AudioHardwareTap?
        var aggregate: AudioHardwareAggregateDevice?
        var ioProc: AudioDeviceIOProcID?
        var signal: DispatchSourceUserDataAdd?
        do {
            // By process for those running now, and by bundle ID for any that start later.
            let excluded = try system.processes.filter { process in
                (try? process.pid) == getpid() || (try? process.bundleID).map { bundleIDs.contains($0) } == true
            }
            let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded.map(\.id))
            description.bundleIDs = bundleIDs
            description.name = "Afterword Call"
            description.muteBehavior = .unmuted
            description.isPrivate = true
            guard let newTap = try system.makeProcessTap(description: description) else {
                throw MacCallCapture.CaptureError.unavailable("record system audio")
            }
            tap = newTap

            let clockUID = try clock.uid
            let subTap: [String: Any] = [
                kAudioSubTapUIDKey: try newTap.uid,
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapDriftCompensationQualityKey: kAudioAggregateDriftCompensationHighQuality,
            ]
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Afterword Call",
                kAudioAggregateDeviceUIDKey: "com.kmedved.afterword.call.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceMainSubDeviceKey: clockUID,
                // With auto-start on, nothing is recorded, Me included, until some app plays something.
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clockUID]],
                kAudioAggregateDeviceTapListKey: [subTap],
            ]
            guard let newAggregate = try system.makeAggregateDevice(description: composition) else {
                throw MacCallCapture.CaptureError.unavailable("combine system audio with the microphone")
            }
            aggregate = newAggregate

            // The clock's own channels come first, then the tap's. A device in the middle of a change can report too few:
            // refused, or Me would be recorded as one of the others.
            let microphoneChannels = try clock.inputChannels
            let tapChannels = Int(try newTap.format.mChannelsPerFrame)
            let expectedTotalChannels = microphoneChannels + tapChannels
            let rate = try newAggregate.nominalSampleRate
            let isFloat = try newAggregate.streams.filter { try $0.direction == .input }.allSatisfy {
                let format = try $0.virtualFormat
                return format.mFormatFlags & kAudioFormatFlagIsFloat != 0 && format.mBitsPerChannel == 32
            }
            guard tapChannels > 0, try newAggregate.inputChannels == expectedTotalChannels, isFloat,
                  let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false) else {
                throw MacCallCapture.CaptureError.unavailable("read system audio with the microphone")
            }
            self.aggregateID = newAggregate.id
            self.expectedMicChannels = microphoneChannels
            self.expectedTapChannels = tapChannels
            self.format = format

            let ring = CallAudioRingBuffer(slotCount: 32, slotCapacity: 4_096)
            self.ring = ring

            let wake = DispatchSource.makeUserDataAddSource(queue: ioQueue)
            wake.setEventHandler {
                if ring.consumeLayoutMismatchNotification() {
                    onLayoutMismatch()
                }
                ring.drain(format: format, into: onCycle)
            }
            wake.resume()
            signal = wake

            // Passing nil queue runs the IOProc directly on Core Audio's real-time thread with zero heap allocations,
            // zero locks, and zero filesystem I/O; `wake.add(data: 1)` signals `ioQueue` lock-free.
            try Self.check(
                AudioDeviceCreateIOProcIDWithBlock(&ioProc, newAggregate.id, nil) { _, input, time, _, _ in
                    let rawHostTime: UInt64? = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee.mHostTime : nil
                    let ok = ring.pushFromRT(
                        input,
                        microphoneChannels: microphoneChannels,
                        expectedTotalChannels: expectedTotalChannels,
                        rawHostTime: rawHostTime
                    )
                    if !ok {
                        if ring.markLayoutMismatch() { wake.add(data: 1) }
                        return
                    }
                    wake.add(data: 1)
                },
                "read the call's audio"
            )
            try Self.check(AudioDeviceStart(newAggregate.id, ioProc), "start recording the call")

            let name = microphone.map { (try? $0.name) ?? "unnamed" } ?? "no microphone"
            summary = "\"\(name)\" (\(microphoneChannels) ch) + system audio (\(tapChannels) ch) at \(Int(rate)) Hz"
        } catch {
            Self.dismantle(tap: tap, aggregate: aggregate, ioProc: ioProc)
            signal?.cancel()
            throw error
        }
        self.signal = signal
        self.tap = tap
        self.aggregate = aggregate
        self.ioProc = ioProc
    }

    deinit { stop() }

    func stop() {
        // Core Audio blocks in AudioDeviceStop/DestroyIOProcID until any active IOProc callback returns,
        // so after `dismantle` no further writes to `ring` can occur.
        Self.dismantle(tap: tap, aggregate: aggregate, ioProc: ioProc)
        (tap, aggregate, ioProc) = (nil, nil, nil)
        if let activeSignal = signal {
            signal = nil
            let ring = self.ring
            let format = self.format
            let onCycle = self.onCycle
            ioQueue.async {
                ring.drain(format: format, into: onCycle)
                activeSignal.cancel()
            }
        }
    }

    private static func dismantle(tap: AudioHardwareTap?, aggregate: AudioHardwareAggregateDevice?, ioProc: AudioDeviceIOProcID?) {
        let system = AudioHardwareSystem.shared
        if let aggregate {
            if let ioProc {
                AudioDeviceStop(aggregate.id, ioProc)
                AudioDeviceDestroyIOProcID(aggregate.id, ioProc)
            }
            try? system.destroyAggregateDevice(aggregate)
        }
        if let tap { try? system.destroyProcessTap(tap) }
    }

    private static func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw MacCallCapture.CaptureError.unavailable("\(what) (error \(status))") }
    }
}

extension AudioHardwareDevice {
    var inputChannels: Int {
        get throws { try inputStreamConfiguration.reduce(0) { $0 + Int($1.mNumberChannels) } }
    }

    /// This device if it is a microphone that can go in an aggregate device. An aggregate can't: a call app that cancels
    /// echo makes one around the real microphone, so the first microphone inside it.
    var recordableInput: AudioHardwareDevice? {
        guard id != kAudioObjectUnknown else { return nil }
        guard (try? transportType) == kAudioDeviceTransportTypeAggregate else { return hasInput ? self : nil }
        let parts = (try? AudioHardwareAggregateDevice(id: id).subdevices) ?? []
        return parts.lazy.map { AudioHardwareDevice(id: $0.id) }.first {
            (try? $0.transportType) != kAudioDeviceTransportTypeAggregate && $0.hasInput
        }
    }
}
#endif
