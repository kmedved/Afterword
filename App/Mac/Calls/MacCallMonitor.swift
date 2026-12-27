#if os(macOS)
import AfterwordCore
import CoreAudio
import Foundation

/// Watches which call apps use the microphone and tells when a call begins and ends (`CallDetector`).
///
/// Core Audio says when an app opens or closes audio (the process list). On macOS 27.3 it never says when one starts or
/// stops using the microphone, although it takes a listener for it, so while an app on the list has audio open that is
/// looked up once a second.
final class MacCallMonitor: @unchecked Sendable {
    /// A call going on.
    struct Call: Sendable, Equatable {
        let source: CallSource
        /// The microphone the app uses, when Core Audio says which.
        var microphoneUID: String?
        /// The app is playing sound (which may be silence).
        var isPlaying: Bool
    }

    private let queue = DispatchQueue(label: "com.kmedved.afterword.call-monitor", qos: .utility)
    private let onUpdate: @MainActor @Sendable ([CallDetector.Event], [Call]) -> Void

    // The rest is `queue`'s.
    private var apps: Set<CallApp> = []
    private var listener: AudioPropertyListener?
    private var processes: [(process: AudioHardwareProcess, source: CallSource)] = []
    private var detector = CallDetector()
    private var timer: (any DispatchSourceTimer)?

    /// `onUpdate` is called once a second during a call, and when one begins or ends.
    init(onUpdate: @escaping @MainActor @Sendable ([CallDetector.Event], [Call]) -> Void) {
        self.onUpdate = onUpdate
    }

    /// Watches these apps from now on; none stops watching.
    func watch(_ apps: Set<CallApp>) {
        queue.async { [self] in
            self.apps = apps
            if apps.isEmpty {
                listener = nil
            } else if listener == nil {
                listener = AudioPropertyListener(
                    AudioHardwareSystem.shared.id, kAudioHardwarePropertyProcessObjectList, queue: queue
                ) { [weak self] in self?.listProcesses() }
            }
            listProcesses()
        }
    }

    private func listProcesses() {
        let all = apps.isEmpty ? [] : (try? AudioHardwareSystem.shared.processes) ?? []
        processes = all.compactMap { process in
            guard let bundleID = try? process.bundleID, let source = CallSource.of(bundleID: bundleID), apps.contains(source.app) else {
                return nil
            }
            return (process, source)
        }
        guard timer == nil, !processes.isEmpty else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.poll() }
        timer.resume()
        self.timer = timer
    }

    private func poll() {
        let activities = processes.map { process, source in
            CallDetector.Activity(
                source: source,
                usesMicrophone: (try? process.isRunningInput) ?? false,
                plays: (try? process.isRunningOutput) ?? false
            )
        }
        let events = detector.update(activities, at: ProcessInfo.processInfo.systemUptime)
        let calls = detector.calls.sorted { $0.bundleID < $1.bundleID }.map { source in
            let own = zip(processes, activities).filter { $0.1.source == source }
            return Call(
                source: source,
                microphoneUID: own.lazy.filter { $0.1.usesMicrophone }.compactMap { Self.microphoneUID(of: $0.0.process) }.first,
                isPlaying: own.contains { $0.1.plays }
            )
        }
        if !events.isEmpty || !calls.isEmpty {
            DispatchQueue.main.async { [onUpdate] in
                MainActor.assumeIsolated { onUpdate(events, calls) }
            }
        }
        if processes.isEmpty, !detector.isWatching {
            timer?.cancel()
            timer = nil
        }
    }

    private static func microphoneUID(of process: AudioHardwareProcess) -> String? {
        let address = PropertyAddress(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
        guard let data = try? process.propertyData(address: address) else { return nil }
        let devices = data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count - bytes.count % MemoryLayout<AudioObjectID>.size, by: MemoryLayout<AudioObjectID>.size).map {
                AudioHardwareDevice(id: bytes.loadUnaligned(fromByteOffset: $0, as: AudioObjectID.self))
            }
        }
        return devices.lazy.compactMap { try? $0.recordableInput?.uid }.first
    }
}
#endif
