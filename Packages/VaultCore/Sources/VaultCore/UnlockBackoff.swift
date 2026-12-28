// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Progressive delay after wrong passphrases. The first few mistakes are free
/// (typos happen); after that each failure makes the next attempt wait longer.
/// Argon2id already costs about a second per guess, so this mainly slows down
/// someone guessing by hand on a phone they picked up.
public struct UnlockBackoff: Codable, Equatable, Sendable {
    public private(set) var failures: Int
    public private(set) var lastFailureMs: UInt64

    public static let freeAttempts = 4

    public init(failures: Int = 0, lastFailureMs: UInt64 = 0) {
        self.failures = failures
        self.lastFailureMs = lastFailureMs
    }

    /// Seconds to wait after `failures` consecutive wrong passphrases.
    public static func delay(afterFailures failures: Int) -> UInt64 {
        switch failures {
        case ..<(freeAttempts + 1): 0
        case freeAttempts + 1: 30
        case freeAttempts + 2: 60
        case freeAttempts + 3: 5 * 60
        case freeAttempts + 4: 15 * 60
        default: 60 * 60
        }
    }

    /// Seconds remaining before another attempt is allowed (0 if allowed now).
    public func secondsRemaining(nowMs: UInt64) -> UInt64 {
        let delayMs = Self.delay(afterFailures: failures) * 1000
        let readyAt = lastFailureMs + delayMs
        // A clock set backwards doesn't shorten the wait below the full delay.
        if nowMs < lastFailureMs { return Self.delay(afterFailures: failures) }
        return readyAt > nowMs ? (readyAt - nowMs + 999) / 1000 : 0
    }

    public mutating func recordFailure(nowMs: UInt64) {
        failures += 1
        lastFailureMs = nowMs
    }

    public mutating func reset() {
        failures = 0
        lastFailureMs = 0
    }
}

/// What the app keeps in the Keychain about wrong passwords: the backoff,
/// the boot session it was measured in, and how many password attempts in a
/// row failed on the unlock screen (for the optional erase after N failed
/// unlocks). Password checks inside an unlocked vault drive the backoff but
/// not `unlockFailures`.
public struct UnlockAttemptRecord: Codable, Equatable, Sendable {
    public var backoff: UnlockBackoff
    public var bootSession: String
    /// Added in M2. Records written before then don't have it and read as 0,
    /// so updating the app never locks anyone out.
    public var unlockFailures: Int

    enum CodingKeys: String, CodingKey { case backoff, bootSession, unlockFailures }

    public init(backoff: UnlockBackoff = UnlockBackoff(), bootSession: String, unlockFailures: Int = 0) {
        self.backoff = backoff
        self.bootSession = bootSession
        self.unlockFailures = unlockFailures
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        backoff = try container.decode(UnlockBackoff.self, forKey: .backoff)
        bootSession = try container.decode(String.self, forKey: .bootSession)
        unlockFailures = max(0, try container.decodeIfPresent(Int.self, forKey: .unlockFailures) ?? 0)
    }
}

/// When the app asks for the password even though Face ID is turned on:
/// after the iPhone restarts, and/or when the password hasn't been typed for
/// a number of days.
public enum PasswordRequirement {
    /// The last time the password was typed correctly, kept in the Keychain.
    public struct Record: Codable, Equatable, Sendable {
        public var bootSession: String
        public var lastPasswordMs: Int64

        public init(bootSession: String, lastPasswordMs: Int64) {
            self.bootSession = bootSession
            self.lastPasswordMs = lastPasswordMs
        }
    }

    public enum Reason: Equatable, Sendable {
        /// The iPhone restarted since the password was last typed.
        case restarted
        /// The password hasn't been typed for this many days.
        case interval(days: Int)
        /// No usable record, or the clock was set back.
        case unknown
    }

    /// Backward clock changes up to this size are tolerated (iOS corrects the
    /// clock over the network now and then); bigger ones fail closed.
    public static let clockSkewMs: Int64 = 5 * 60_000

    /// Why the password is needed now, or nil if Face ID may be used.
    ///
    /// - Parameters:
    ///   - bootSession: this boot's ID, or nil if it couldn't be read (which
    ///     counts as a restart).
    ///   - everyDays: nil for "never".
    public static func reason(record: Record?, afterRestart: Bool, everyDays: Int?,
                              bootSession: String?, nowMs: Int64) -> Reason? {
        guard afterRestart || everyDays != nil else { return nil }
        guard let record else { return .unknown }
        if afterRestart {
            guard let bootSession, record.bootSession == bootSession else { return .restarted }
        }
        if let days = everyDays {
            if nowMs + clockSkewMs < record.lastPasswordMs { return .unknown }
            if nowMs - record.lastPasswordMs >= Int64(days) * 86_400_000 { return .interval(days: days) }
        }
        return nil
    }
}
