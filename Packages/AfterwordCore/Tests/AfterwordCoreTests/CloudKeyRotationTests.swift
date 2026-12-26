import Foundation
import Security
import Synchronization
import Testing
@testable import AfterwordCore

@Suite("Several API keys for a provider")
struct CloudKeyRotationTests {
    private let day0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let first = CloudAPIKey("sk-ant-first-1111", for: .anthropic)
    private let backup = CloudAPIKey("sk-ant-backup-2222", for: .anthropic)
    private let gemini = CloudAPIKey("AIza-3333", for: .google)
    private let openAI = CloudAPIKey("sk-4444", for: .openai)
    private let request = DictationCleanupRequest(
        text: "ship it", style: .clean, appBundleID: nil, vocabulary: DictationVocabulary()
    )

    /// The providers: which keys they refuse and with what, and the keys they were asked with, in order.
    private final class Providers: Sendable {
        private let state: Mutex<(refusals: [String: Int], asked: [String])>

        init(refusing refusals: [String: Int] = [:]) { state = Mutex((refusals, [])) }

        var asked: [String] { state.withLock { $0.asked } }
        func refuse(_ refusals: [String: Int]) { state.withLock { $0.refusals = refusals } }

        var client: CloudTextClient {
            CloudTextClient { [self] request in
                let header = { request.value(forHTTPHeaderField: $0) }
                let key = header("x-api-key") ?? header("x-goog-api-key") ?? header("Authorization")!.replacingOccurrences(of: "Bearer ", with: "")
                let status = state.withLock { state in
                    state.asked.append(key)
                    return state.refusals[key] ?? 200
                }
                let body = switch request.url!.host! {
                case "api.anthropic.com": #"{"stop_reason":"end_turn","content":[{"type":"text","text":"Ship it."}]}"#
                case "api.openai.com": #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Ship it."}]}]}"#
                default: #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Ship it."}]}}]}"#
                }
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
        }
    }

    private func withStore(_ body: (CloudCleanupFailureStore, UserDefaults) async throws -> Void) async throws {
        let suite = "afterword.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(CloudCleanupFailureStore(defaults: defaults), defaults)
    }

    private func stage(
        _ model: CloudTextModel, isAutomatic: Bool, keys: [CloudAPIKey], _ failures: CloudCleanupFailureStore,
        _ providers: Providers, now: Date? = nil
    ) -> CloudFailoverCleanupStage {
        let now = now ?? day0
        return CloudFailoverCleanupStage(
            config: DictationCloudCleanupConfig(model: model), isAutomatic: isAutomatic, extraDeniedBundleIDs: nil,
            apiKeys: { provider in keys.filter { $0.provider == provider } }, failures: failures, client: providers.client,
            now: { now }
        )
    }

    // MARK: Rotation

    @Test("A key out of credit gives way to the backup in the same cleanup, then rests for a week by itself")
    func backupAnswersInTheSameCall() async throws {
        try await withStore { (failures, defaults) async throws in
            let providers = Providers(refusing: [first.value: 402])
            // By name, so the backup is the only one that may answer.
            let claude = stage(.sonnet55, isAutomatic: false, keys: [first, backup, gemini], failures, providers)
            #expect(try await claude.cleanup(request) == "Ship it.")
            #expect(providers.asked == [first.value, backup.value])
            #expect(failures.isBackedOff(first, now: day0) && !failures.isBackedOff(backup, now: day0))
            // One key still works, so nothing warns.
            #expect(CloudCleanupFailure.pausing([first, backup], in: failures.active(now: day0)) == nil)

            // Next time only the backup is asked; a week on, the first is again.
            #expect(try await claude.cleanup(request) == "Ship it.")
            #expect(providers.asked == [first.value, backup.value, backup.value])
            providers.refuse([:])
            let later = stage(.sonnet55, isAutomatic: false, keys: [first, backup], failures, providers, now: day0 + 7 * 86_400)
            #expect(try await later.cleanup(request) == "Ship it.")
            #expect(providers.asked.last == first.value)

            // What's saved names the key by its hash alone.
            failures.record(first, statusCode: 402, now: day0)
            let saved = String(decoding: try #require(defaults.data(forKey: CloudCleanupFailureStore.defaultKey)), as: UTF8.self)
            #expect(saved.contains(first.id) && !saved.contains("sk-ant") && !saved.contains("1111"))
        }
    }

    @Test("Every refusal moves on to the next key; trouble another key wouldn't cure doesn't", arguments: [401, 402, 403, 429, 503])
    func whatRotates(status: Int) async throws {
        try await withStore { (failures, _) async throws in
            let providers = Providers(refusing: [first.value: status])
            let claude = stage(.sonnet55, isAutomatic: false, keys: [first, backup], failures, providers)
            if CloudCleanupFailure.isAuthOrBillingStatus(status) {
                #expect(try await claude.cleanup(request) == "Ship it.")
                #expect(providers.asked == [first.value, backup.value])
            } else {
                await #expect { try await claude.cleanup(request) } throws: { CloudTextError.httpStatus(of: $0) == status }
                #expect(providers.asked == [first.value] && failures.active(now: day0).isEmpty)
            }
        }
    }

    @Test("A model chosen by name asks all its provider's keys and never another provider")
    func namedModelStaysWithItsProvider() async throws {
        try await withStore { (failures, _) async throws in
            let providers = Providers(refusing: [first.value: 402, backup.value: 401])
            let claude = stage(.opus55, isAutomatic: false, keys: [first, backup, gemini, openAI], failures, providers)
            // Both refuse: it reports the first refusal, then doesn't ask again.
            await #expect { try await claude.cleanup(request) } throws: { CloudTextError.httpStatus(of: $0) == 402 }
            await #expect(throws: CloudTextError.backedOff(.anthropic)) { try await claude.cleanup(request) }
            #expect(providers.asked == [first.value, backup.value])

            let keys = [first, backup, gemini, openAI]
            func isPaused(_ isAutomatic: Bool) -> Bool {
                CloudCleanupFailover.isPaused(primary: .opus55, isAutomatic: isAutomatic, failures: failures, apiKeys: { provider in
                    keys.filter { $0.provider == provider }
                }, now: day0)
            }
            #expect(isPaused(false) && !isPaused(true))
            #expect(CloudCleanupFailure.pausing([first, backup], in: failures.active(now: day0))?.provider == .anthropic)
        }
    }

    @Test("Automatic goes on to the next provider only once all of a provider's keys are refused")
    func automaticAsksEveryKeyFirst() async throws {
        try await withStore { (failures, _) async throws in
            let spare = CloudAPIKey("AIza-5555", for: .google), keys = [first, backup, gemini, spare, openAI]
            let providers = Providers(refusing: [gemini.value: 402, spare.value: 402, openAI.value: 403, first.value: 402])
            let automatic = stage(.gemini35FlashLite, isAutomatic: true, keys: keys, failures, providers)
            #expect(try await automatic.cleanup(request) == "Ship it.")
            #expect(providers.asked == [gemini.value, spare.value, openAI.value, first.value, backup.value])
            #expect(try await automatic.cleanup(request) == "Ship it.")
            #expect(providers.asked.count == 6 && providers.asked.last == backup.value)

            func prewarmed() -> CloudTextModel? {
                CloudCleanupFailover.prewarmModel(primary: .gemini35FlashLite, isAutomatic: true, failures: failures, apiKeys: { provider in
                    keys.filter { $0.provider == provider }
                }, now: day0)
            }
            #expect(prewarmed() == .sonnet55)
            // Gemini is back as soon as one of its keys is.
            failures.clear([spare])
            #expect(prewarmed() == .gemini35FlashLite)
            providers.refuse([:])
            #expect(try await automatic.cleanup(request) == "Ship it.")
            #expect(providers.asked.last == spare.value)
        }
    }

    @Test("What the owner taps and waits for asks a paused key last rather than not at all")
    func asksPaused() async throws {
        try await withStore { (failures, _) async throws in
            failures.record(first, statusCode: 402, now: day0)
            var asked: [String] = []
            let reply = try await failures.rotate(through: [first, backup], asksPaused: true, now: day0) { key in
                asked.append(key.value)
                if key == backup { throw CloudTextError.httpError(402, "") }
                return "summary"
            }
            #expect(reply == "summary" && asked == [backup.value, first.value])
            #expect(!failures.isBackedOff(first, now: day0) && failures.isBackedOff(backup, now: day0))
        }
    }

    // MARK: Keys

    @Test("A key saved by an older build is the first one, and backups follow it")
    func savedKeys() {
        func item(_ account: String, _ key: String, synced: Bool = true) -> [String: Any] {
            [kSecAttrAccount as String: account, kSecValueData as String: Data(key.utf8), kSecAttrSynchronizable as String: synced ? 1 : 0]
        }
        let old = ProviderKeyStore.slots(in: [item("anthropic-api-key", "sk-ant-first-1111\n"), item("google-api-key", "AIza-3333", synced: false)])
        #expect(old[.anthropic]?.keys(for: .anthropic) == [first])
        #expect(old[.google]?.keys(for: .google) == [gemini] && old[.openai] == nil)

        let several = ProviderKeyStore.slots(in: [
            item("anthropic-api-key-3", "sk-ant-third"), item("anthropic-api-key-2", backup.value), item("anthropic-api-key", first.value),
            item("anthropic-api-key-9", "not ours"),
        ])
        #expect(several[.anthropic]?.keys(for: .anthropic).map(\.value) == [first.value, backup.value, "sk-ant-third"])
    }

    @Test("A key synced from another device wins over this one's in the same place; a gap or a repeat is passed over")
    func syncedWins() {
        var slots = ProviderKeyStore.Slots(local: [0: "old", 1: "spare"])
        #expect(slots.keys(for: .google).map(\.value) == ["old", "spare"])
        slots.synced = [0: "new"]
        #expect(slots.keys(for: .google).map(\.value) == ["new", "spare"])
        slots = ProviderKeyStore.Slots(synced: [1: "a", 2: "a", 4: "b"])
        #expect(slots.keys(for: .google).map(\.value) == ["a", "b"])
    }

    @Test("Settings adds after, replaces in place and closes the gap; an edited key's backoff goes with it")
    func edits() async throws {
        let keys = [first.value, backup.value]
        #expect(ProviderKeyEdit.add(" third ").applied(to: keys) == keys + ["third"])
        #expect(ProviderKeyEdit.add(first.value).applied(to: keys) == keys)
        #expect(ProviderKeyEdit.add("  ").applied(to: []) == [])
        #expect(ProviderKeyEdit.replace(first, with: "new").applied(to: keys) == ["new", backup.value])
        #expect(ProviderKeyEdit.replace(gemini, with: "new").applied(to: keys) == keys + ["new"])
        #expect(ProviderKeyEdit.remove(first).applied(to: keys) == [backup.value])

        try await withStore { (failures, _) async throws in
            for key in [first, backup] { failures.record(key, statusCode: 402, now: day0) }
            failures.clear(ProviderKeyEdit.replace(first, with: "new").touched(for: .anthropic))
            #expect(!failures.isBackedOff(first, now: day0) && failures.isBackedOff(backup, now: day0))
            #expect(!failures.isBackedOff(CloudAPIKey("new", for: .anthropic), now: day0))
            // The same key saved again, after a top-up.
            failures.clear(ProviderKeyEdit.add(backup.value).touched(for: .anthropic))
            #expect(failures.active(now: day0).isEmpty)
        }
    }

    @Test("A key's name is the same everywhere, differs by provider and gives nothing away")
    func names() {
        #expect(first.id == CloudAPIKey(first.value, for: .anthropic).id && first.id != backup.id)
        #expect(first.id != CloudAPIKey(first.value, for: .openai).id)
        #expect(first.id.hasPrefix("anthropic:") && first.id.count == "anthropic:".count + 16)
        #expect(first.masked == "••••1111")
    }
}
