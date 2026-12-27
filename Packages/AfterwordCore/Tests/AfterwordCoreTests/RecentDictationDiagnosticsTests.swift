import Foundation
import Testing
@testable import AfterwordCore

struct DictationContextDefaultMigrationTests {
    private let folder = TemporaryFolder()
    private let legacy = DictationCloudSettings(sendSurroundingContext: false)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    #if !AFTERWORD_DISTRIBUTION
    @Test func upgradesPersistedPreferencesAndAdvancesTheClockOnce() throws {
        // A device can have old preferences before it ever saved a sync ledger.
        var ledger = DictationCloudSettingsLedger()
        let didMigrate = ledger.reconcileForSync(legacy, now: now)
        #expect(didMigrate)
        let migrated = try #require(ledger.pending)
        #expect(migrated.sendSurroundingContext)
        #expect(migrated.modifiedAt == now)

        // The first launch can end before the preferences were written.
        ledger = try reload(ledger)
        let didRepeatMigration = ledger.reconcileForSync(legacy, now: now.addingTimeInterval(60))
        #expect(!didRepeatMigration)
        #expect(ledger.pending == migrated)
        ledger.didApply(migrated)
        #expect(ledger.pending == nil)
    }

    @Test func laterOptOutSurvivesRestartsAndStaleCloudRecords() throws {
        var ledger = DictationCloudSettingsLedger()
        ledger.reconcileLocal(legacy)
        var remote = legacy
        remote.modifiedAt = now.addingTimeInterval(60)
        let fetchedLegacy = ledger.merge(remote)
        #expect(fetchedLegacy)

        let didMigrate = ledger.reconcileForSync(legacy, now: now)
        #expect(didMigrate)
        let migrated = try #require(ledger.pending)
        #expect(migrated.modifiedAt > remote.modifiedAt)
        ledger.didApply(migrated)

        let didRecordOptOut = ledger.reconcileForSync(legacy, now: now)
        #expect(didRecordOptOut)
        let optedOut = try #require(ledger.current)
        #expect(!optedOut.sendSurroundingContext)
        #expect(optedOut.modifiedAt > migrated.modifiedAt)

        ledger = try reload(ledger)
        let didEditOnRestart = ledger.reconcileForSync(legacy, now: now.addingTimeInterval(120))
        let acceptedStaleRecord = ledger.merge(migrated)
        let acceptedOptOut = ledger.merge(optedOut)
        #expect(!didEditOnRestart)
        #expect(!acceptedStaleRecord)
        #expect(acceptedOptOut)
        #expect(ledger.pending == nil)
        #expect(ledger.current == optedOut)
    }

    /// The iPhone whose Claude key ran out of credit: chosen by name before settings synced, so nothing ever fell back.
    private let claude = DictationCloudSettings(cleanupTier: .anthropicCloud, cloudModel: .sonnet55, useCloudInAutomatic: false, sendSurroundingContext: false)

    @Test func anEarlierClaudeChoiceBecomesAutomaticWithGeminiOnce() throws {
        // An older build's ledger knows these preferences and no edit of them. No saved refusal is needed.
        var ledger = DictationCloudSettingsLedger()
        ledger.reconcileLocal(claude)
        let didMigrate = ledger.reconcileForSync(claude, now: now)
        #expect(didMigrate)
        let migrated = try #require(ledger.pending)
        #expect(migrated == DictationCloudSettings(modifiedAt: now)) // both defaults, in the one edit every device gets
        ledger.didApply(migrated)

        // Claude chosen by name from here on is kept.
        let didChoose = ledger.reconcileForSync(claude, now: now.addingTimeInterval(60))
        #expect(didChoose)
        ledger = try reload(ledger)
        let didEditAgain = ledger.reconcileForSync(claude, now: now.addingTimeInterval(120))
        #expect(!didEditAgain && ledger.pending == nil)
        #expect(ledger.current?.hasSameChoices(as: claude) == true)
    }

    @Test func aModelChosenSinceSettingsSyncedOrFromAnotherProviderStays() throws {
        var chosen = claude
        chosen.sendSurroundingContext = true
        // Chosen here, or on another device, since settings began to sync.
        var here = DictationCloudSettingsLedger(), elsewhere = DictationCloudSettingsLedger()
        here.reconcileLocal(DictationCloudSettings())
        let recorded = here.reconcileForSync(chosen, now: now)
        #expect(recorded && here.current?.hasSameChoices(as: chosen) == true)
        elsewhere.reconcileLocal(chosen)
        chosen.modifiedAt = now
        elsewhere.merge(chosen)
        let changed = elsewhere.reconcileForSync(chosen, now: now.addingTimeInterval(60))
        #expect(!changed && elsewhere.current == chosen)

        for model in [CloudTextModel.gemini35FlashLite, .gpt61Terra, .gpt62Sol] {
            var ledger = DictationCloudSettingsLedger()
            let named = DictationCloudSettings(cleanupTier: .anthropicCloud, cloudModel: model)
            let didMigrate = ledger.reconcileForSync(named, now: now)
            #expect(!didMigrate && ledger.current == nil)
        }
    }

    @Test func theKeyboardReadsAnEarlierClaudeChoiceAsAutomaticBeforeTheAppRuns() throws {
        let bridge = KeyboardBridge(directory: folder.url)
        let file = folder.url.appendingPathComponent("preferences.json")
        let earlier = Data(#"{"style":"clean","hostCleanupTier":"anthropicCloud","hostCloudModel":"claude-sonnet-5-5"}"#.utf8)
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try earlier.write(to: file)
        #expect(bridge.preferences.cloudSettings == DictationCloudSettings())

        // The app then finds it changed, and every device gets it.
        var ledger = DictationCloudSettingsLedger()
        ledger.reconcileLocal(DictationCloudSettings(cleanupTier: .anthropicCloud, cloudModel: .sonnet55))
        let isUploaded = ledger.reconcileForSync(bridge.preferences.cloudSettings, now: now)
        #expect(isUploaded && ledger.current == DictationCloudSettings(modifiedAt: now))

        // Chosen in this build, it stays.
        bridge.updatePreferences { $0.cloudSettings = claude }
        #expect(bridge.preferences.cloudSettings == claude)
    }

    private func reload(_ ledger: DictationCloudSettingsLedger) throws -> DictationCloudSettingsLedger {
        try JSONDecoder().decode(DictationCloudSettingsLedger.self, from: JSONEncoder().encode(ledger))
    }
    #else
    @Test func distributionLeavesOldPreferencesAndCloudStateAlone() {
        var ledger = DictationCloudSettingsLedger()
        let didEdit = ledger.reconcileForSync(legacy, now: now)
        #expect(!didEdit)
        #expect(ledger.current == nil)
        #expect(ledger.pending == nil)

        let claude = DictationCloudSettings(cleanupTier: .anthropicCloud, cloudModel: .sonnet55)
        let didChange = ledger.reconcileForSync(claude, now: now)
        #expect(didChange && ledger.current?.hasSameChoices(as: claude) == true)
    }
    #endif
}

#if !AFTERWORD_DISTRIBUTION
struct RecentDictationDiagnosticsTests {
    @Test @MainActor func keepsOnlyTheLatestFifteenInsertions() throws {
        let suite = "RecentDictationDiagnosticsTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stop = Date(timeIntervalSince1970: 1_800_000_000)
        for count in 1...18 {
            var entry = RecentDictationDiagnostic(
                timestamp: stop, winner: .hubStream, audioSeconds: Double(count), stopTailBytes: 0, asrMs: 15
            )
            entry.didInsert(at: stop.addingTimeInterval(0.125))
            RecentDictationDiagnostics.record(entry, in: defaults)
        }
        let reloaded = RecentDictationDiagnostics.entries(in: UserDefaults(suiteName: suite))
        #expect(reloaded.map(\.audioSeconds) == (4...18).reversed().map(Double.init))
        #expect(reloaded.allSatisfy { $0.stopToInsertMs == 125 && $0.stopTailBytes == 0 })
    }

    @Test func distinguishesCleanupResults() {
        typealias Cleanup = RecentDictationDiagnostic.Cleanup
        #expect(Cleanup(outcome: .applied).status == .applied)
        #expect(Cleanup(outcome: .failed, reason: "over_trimmed").status == .guardRejected)
        #expect(Cleanup(outcome: .skipped, reason: "short_clean").status == .shortClean)
        #expect(Cleanup(outcome: .failed, httpStatus: 402).status == .billing)
        #expect(Cleanup(outcome: .applied, httpStatus: 402, localFallback: true).status == .localFallback)
    }
}
#endif
