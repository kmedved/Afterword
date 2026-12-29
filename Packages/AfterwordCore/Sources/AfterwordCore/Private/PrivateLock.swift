import Foundation

/// When the Private section locks by itself: a minute after Afterword is left, and after five without anything being done
/// in it. Times are on a clock that keeps going while the device sleeps and that no one can set back.
public struct PrivateLockTimer: Sendable, Equatable {
    public static let awayLimit = Duration.seconds(60)
    public static let idleLimit = Duration.seconds(300)

    private var lastUse: ContinuousClock.Instant
    private var leftAt: ContinuousClock.Instant?

    public init(unlockedAt now: ContinuousClock.Instant) { lastUse = now }

    /// Something was done in the section, or it is playing or transcribing. Being away doesn't end by that.
    public mutating func use(at now: ContinuousClock.Instant) { lastUse = max(lastUse, now) }

    /// Another app is in front, or the device's screen is off.
    public mutating func leave(at now: ContinuousClock.Instant) { leftAt = leftAt ?? now }

    /// Back in front. Ask `isOver` first: coming back late doesn't count as coming back.
    public mutating func comeBack(at now: ContinuousClock.Instant) {
        leftAt = nil
        use(at: now)
    }

    public var deadline: ContinuousClock.Instant {
        let idle = lastUse.advanced(by: Self.idleLimit)
        return leftAt.map { min(idle, $0.advanced(by: Self.awayLimit)) } ?? idle
    }

    public func isOver(at now: ContinuousClock.Instant) -> Bool { now >= deadline }
}
