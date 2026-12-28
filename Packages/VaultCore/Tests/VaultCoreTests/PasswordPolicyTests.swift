// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import VaultCore

@Suite struct UnlockAttemptRecordTests {
    @Test func recordsFromBeforeM2DecodeWithZeroUnlockFailures() throws {
        // Exactly what the app stored before the erase-after-N option existed.
        let old = Data(#"{"backoff":{"failures":3,"lastFailureMs":1234},"bootSession":"ABC-123"}"#.utf8)
        let record = try JSONDecoder().decode(UnlockAttemptRecord.self, from: old)
        #expect(record.backoff == UnlockBackoff(failures: 3, lastFailureMs: 1234))
        #expect(record.bootSession == "ABC-123")
        #expect(record.unlockFailures == 0)
    }

    @Test func roundTripsAndClampsNegativeCounts() throws {
        let record = UnlockAttemptRecord(backoff: UnlockBackoff(failures: 7, lastFailureMs: 9), bootSession: "boot", unlockFailures: 6)
        let decoded = try JSONDecoder().decode(UnlockAttemptRecord.self, from: JSONEncoder().encode(record))
        #expect(decoded == record)

        let negative = Data(#"{"backoff":{"failures":0,"lastFailureMs":0},"bootSession":"b","unlockFailures":-4}"#.utf8)
        #expect(try JSONDecoder().decode(UnlockAttemptRecord.self, from: negative).unlockFailures == 0)
    }
}

@Suite struct PasswordRequirementTests {
    let day: Int64 = 86_400_000
    let now: Int64 = 1_800_000_000_000

    func reason(_ record: PasswordRequirement.Record?, restart: Bool = false, every: Int? = nil,
                boot: String? = "boot-1", now: Int64? = nil) -> PasswordRequirement.Reason? {
        PasswordRequirement.reason(record: record, afterRestart: restart, everyDays: every, bootSession: boot, nowMs: now ?? self.now)
    }

    @Test func nothingIsRequiredWhenBothOptionsAreOff() {
        // Even with no record at all (for example right after updating).
        #expect(reason(nil) == nil)
        #expect(reason(.init(bootSession: "old", lastPasswordMs: 0)) == nil)
    }

    @Test func missingRecordFailsClosedWhenAnOptionIsOn() {
        #expect(reason(nil, restart: true) == .unknown)
        #expect(reason(nil, every: 7) == .unknown)
    }

    @Test func afterRestart() {
        let record = PasswordRequirement.Record(bootSession: "boot-1", lastPasswordMs: now - 40 * day)
        #expect(reason(record, restart: true) == nil)
        #expect(reason(record, restart: true, boot: "boot-2") == .restarted)
        #expect(reason(record, restart: true, boot: nil) == .restarted)
    }

    @Test func everyNDays() {
        let record = PasswordRequirement.Record(bootSession: "boot-1", lastPasswordMs: now - 7 * day + 1)
        #expect(reason(record, every: 7) == nil)
        #expect(reason(record, every: 7, now: now + 1) == .interval(days: 7))
        #expect(reason(record, every: 3) == .interval(days: 3))
        // A different boot doesn't matter when only the interval is on.
        #expect(reason(record, every: 7, boot: "boot-9") == nil)
    }

    @Test func smallClockCorrectionsAreToleratedButSettingItBackIsNot() {
        let record = PasswordRequirement.Record(bootSession: "boot-1", lastPasswordMs: now)
        #expect(reason(record, every: 7, now: now - 4 * 60_000) == nil)
        #expect(reason(record, every: 7, now: now - 6 * 60_000) == .unknown)
        #expect(reason(record, every: 7, now: now - 3 * day) == .unknown)
    }

    @Test func bothOptionsTogether() {
        let fresh = PasswordRequirement.Record(bootSession: "boot-1", lastPasswordMs: now - day)
        #expect(reason(fresh, restart: true, every: 14) == nil)
        #expect(reason(fresh, restart: true, every: 14, boot: "boot-2") == .restarted)
        let stale = PasswordRequirement.Record(bootSession: "boot-1", lastPasswordMs: now - 15 * day)
        #expect(reason(stale, restart: true, every: 14) == .interval(days: 14))
    }
}
