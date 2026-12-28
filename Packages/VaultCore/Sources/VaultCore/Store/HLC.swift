// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Hybrid logical clock timestamp packed into 64 bits:
/// the top 48 bits are wall-clock milliseconds since 1970, the low 16 bits a
/// counter that breaks ties and absorbs small clock regressions. Ordering is
/// plain integer ordering.
public struct HLCTimestamp: Comparable, Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public init(milliseconds: UInt64, counter: UInt16) {
        rawValue = milliseconds << 16 | UInt64(counter)
    }

    public var milliseconds: UInt64 { rawValue >> 16 }
    public var counter: UInt16 { UInt16(truncatingIfNeeded: rawValue) }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Issues strictly increasing timestamps, even if the wall clock moves backwards.
public struct HybridLogicalClock: Sendable {
    public private(set) var last: HLCTimestamp

    public init(last: HLCTimestamp = HLCTimestamp(rawValue: 0)) {
        self.last = last
    }

    public mutating func now(wallClockMs: UInt64 = currentMilliseconds()) -> HLCTimestamp {
        let next: HLCTimestamp
        if wallClockMs > last.milliseconds {
            next = HLCTimestamp(milliseconds: wallClockMs, counter: 0)
        } else if last.counter < UInt16.max {
            next = HLCTimestamp(milliseconds: last.milliseconds, counter: last.counter + 1)
        } else {
            next = HLCTimestamp(milliseconds: last.milliseconds + 1, counter: 0)
        }
        last = next
        return next
    }

    /// Merges a timestamp seen from elsewhere (used by v2 sync and restores).
    public mutating func observe(_ remote: HLCTimestamp) {
        if remote > last { last = remote }
    }

    public static func currentMilliseconds() -> UInt64 {
        UInt64(max(0, Date().timeIntervalSince1970 * 1000))
    }
}
