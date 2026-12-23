import CoreHaptics
import Foundation
import AfterwordCore

/// Key-tap haptics through Core Haptics (`CHHapticEngine`): one prebuilt crisp transient, no
/// audio graph, `isAutoShutdownEnabled` (powers down when idle), and a lazy restart on the next
/// key tap after iOS stops or resets it.
@MainActor
final class CoreHapticsKeyTickDriver {
    /// Minimum pause after a failed rebuild before trying again, so an unavailable haptic
    /// server (for example during an audio interruption) never stalls typing.
    private static let failureCooldown: TimeInterval = 0.5

    private let supportsHaptics: Bool
    private var engine: CHHapticEngine?
    private var player: CHHapticPatternPlayer?
    private var needsStart = true
    private var needsRebuild = false
    private var lastFailureAt: TimeInterval = -.infinity

    init(supportsHaptics: Bool = CHHapticEngine.capabilitiesForHardware().supportsHaptics) {
        self.supportsHaptics = supportsHaptics
    }

    /// Warms up the engine asynchronously when the keyboard appears, without blocking the
    /// first frame.
    func prepare() {
        guard ensureReady(), needsStart, let engine else { return }
        needsStart = false
        engine.start { [weak self] error in
            guard error != nil else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.needsStart = true
                }
            }
        }
    }

    /// Plays the prebuilt transient tap, lazily starting or rebuilding the
    /// engine once if iOS stopped or reset it.
    func tick() {
        guard supportsHaptics else { return }
        if playIfReady() { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFailureAt >= Self.failureCooldown else { return }
        tearDown()
        if !playIfReady() {
            lastFailureAt = now
            tearDown()
        }
    }

    /// Stops the engine and releases its player so idle/hidden memory and Taptic power
    /// stay zero.
    func tearDown() {
        player = nil
        engine?.stop(completionHandler: nil)
        engine = nil
        needsStart = true
        needsRebuild = false
    }

    private func playIfReady() -> Bool {
        guard ensureReady(), let engine else { return false }
        if needsStart {
            do {
                try engine.start()
                needsStart = false
            } catch {
                needsStart = true
                return false
            }
        }
        guard let player else { return false }
        do {
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            needsStart = true
            return false
        }
    }

    private func ensureReady() -> Bool {
        guard supportsHaptics else { return false }
        if engine == nil {
            do {
                let created = try CHHapticEngine()
                created.playsHapticsOnly = true
                created.isAutoShutdownEnabled = true
                created.stoppedHandler = { [weak self] _ in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.needsStart = true
                        }
                    }
                }
                created.resetHandler = { [weak self] in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.handleReset()
                        }
                    }
                }
                engine = created
                needsStart = true
                needsRebuild = true
            } catch {
                return false
            }
        }
        if needsRebuild || player == nil {
            guard let engine else { return false }
            do {
                let event = CHHapticEvent(
                    eventType: .hapticTransient,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.45),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.85),
                    ],
                    relativeTime: 0
                )
                player = try engine.makePlayer(with: CHHapticPattern(events: [event], parameters: []))
                needsRebuild = false
            } catch {
                player = nil
                needsRebuild = true
                return false
            }
        }
        return player != nil
    }

    private func handleReset() {
        player = nil
        needsRebuild = true
        needsStart = true
    }
}
