import Foundation
import Synchronization
import Testing
@testable import AfterwordCore

@Suite("Phase 4 Cleanup Engines, Custom Modes, Privacy Deny-List, and Edit Mode")
struct Phase4CleanupTests {
    @Test("Privacy deny-list blocks built-in password managers and custom bundle IDs")
    func privacyDenyList() {
        #expect(DictationPrivacyDenyList.isDenied(bundleID: "com.1password.1password"))
        #expect(DictationPrivacyDenyList.isDenied(bundleID: "com.bitwarden.desktop"))
        #expect(DictationPrivacyDenyList.isDenied(bundleID: "com.apple.Passwords"))
        #expect(DictationPrivacyDenyList.isDenied(bundleID: "COM.APPLE.KEYCHAINACCESS"))
        #expect(!DictationPrivacyDenyList.isDenied(bundleID: "com.apple.TextEdit"))
        #expect(DictationPrivacyDenyList.isDenied(bundleID: "com.company.secret", extraDenied: ["com.company.secret"]))
        // Fail closed when the frontmost app cannot be identified.
        #expect(DictationPrivacyDenyList.isDenied(bundleID: nil))
        #expect(DictationPrivacyDenyList.isDenied(bundleID: "   "))
    }

    @Test("Loopback check enforces local-only endpoints by default")
    func loopbackCheck() {
        #expect(DictationCloudCleanupConfig.isLoopbackURL(URL(string: "http://127.0.0.1:11434/v1/chat/completions")!))
        #expect(DictationCloudCleanupConfig.isLoopbackURL(URL(string: "http://localhost:8080/v1/chat/completions")!))
        #expect(DictationCloudCleanupConfig.isLoopbackURL(URL(string: "http://[::1]:8080/v1/chat/completions")!))
        #expect(!DictationCloudCleanupConfig.isLoopbackURL(URL(string: "https://example.com/v1/chat/completions")!))
        #expect(!DictationCloudCleanupConfig.isLoopbackURL(URL(string: "http://192.168.1.50:11434/v1/chat/completions")!))
    }

    private static let prompt = DictationCleanupPromptBuilder.build(request: DictationCleanupRequest(
        text: "Let's meet Tuesday, actually Wednesday at 3.",
        style: .clean,
        appBundleID: "com.apple.mail",
        vocabulary: DictationVocabulary(terms: ["Afterword", "CloudKit"])
    ))

    /// The request a cleanup with `model` sends, and its body.
    private func sentRequest(_ model: CloudTextModel) async throws -> (request: URLRequest, body: [String: Any]) {
        nonisolated(unsafe) var sent: URLRequest?
        let client = CloudTextClient { request in
            sent = request
            throw URLError(.cancelled)
        }
        _ = try? await client.cleanup(prompt: Self.prompt, apiKey: " secret-key\n", config: DictationCloudCleanupConfig(model: model, timeoutMs: 2_500))
        let request = try #require(sent)
        return (request, try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]))
    }

    private func cleanupText(_ reply: String, status: Int = 200, from provider: DictationCloudProvider) throws -> String {
        try CloudTextClient.text(in: Data(reply.utf8), status: status, from: provider)
    }

    @Test("Claude requests cache the prompt, fall back server-side and use each model's own thinking")
    func anthropicRequests() async throws {
        #expect(!Self.prompt.isEditMode)
        #expect(Self.prompt.systemPrompt.contains("Afterword"))
        #expect(!Self.prompt.userPrompt.contains("surrounding_context"))

        let (request, json) = try await sentRequest(.opus55)
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "server-side-fallback-2026-07-01")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "secret-key")
        #expect(request.timeoutInterval == 2.5)
        #expect(json["model"] as? String == "claude-opus-5-5")
        #expect(json["fallbacks"] as? String == "default")
        #expect((json["max_tokens"] as? Int ?? 0) >= 1_024)
        #expect((json["output_config"] as? [String: Any])?["effort"] as? String == "low")
        let cacheControl = try #require((json["system"] as? [[String: Any]])?.first?["cache_control"] as? [String: Any])
        #expect(cacheControl["type"] as? String == "ephemeral")

        // Haiku 5.5 disables thinking; Sonnet 5.5 disables standalone thinking via between_tools.
        let haiku = try await sentRequest(.haiku55).body
        #expect((haiku["thinking"] as? [String: Any])?["type"] as? String == "disabled")
        #expect(haiku["output_config"] == nil)
        let sonnet = try await sentRequest(.sonnet55).body
        #expect((sonnet["thinking"] as? [String: Any])?["type"] as? String == "between_tools")
    }

    @Test("Claude's stop_reason is read before its text, and a refusal or a cut-off reply is never text")
    func anthropicReplies() throws {
        #expect(try cleanupText(#"{"stop_reason":"end_turn","content":[{"type":"text","text":"Let's meet Wednesday at 3."}]}"#, from: .anthropic) == "Let's meet Wednesday at 3.")
        #expect(throws: CloudTextError.truncated("max_tokens")) {
            try cleanupText(#"{"stop_reason":"max_tokens","content":[{"type":"text","text":"Let's meet"}]}"#, from: .anthropic)
        }
        #expect(throws: CloudTextError.refused("refusal")) {
            try cleanupText(#"{"stop_reason":"refusal","content":[{"type":"text","text":"I cannot assist with that."}]}"#, from: .anthropic)
        }
        #expect(throws: CloudTextError.httpError(503, "overloaded")) { try cleanupText("overloaded", status: 503, from: .anthropic) }
    }

    @Test("Select-to-Rewrite Edit Mode passes selected text to cleanup and replaces directly; secure target disables it")
    func selectToRewriteEditMode() async {
        struct MockRewriteStage: DictationCleanupStage {
            var displayName: String { "Mock" }
            func cleanup(_ request: DictationCleanupRequest) async throws -> String {
                let prompt = DictationCleanupPromptBuilder.build(request: request)
                if prompt.isEditMode, let selected = request.selectedText {
                    return selected.uppercased()
                }
                return request.text
            }
        }

        var prefs = MacDictationPreferences()
        prefs.editModeEnabled = true

        let normalOut = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "make this uppercase",
                appBundleID: "com.apple.TextEdit",
                textBefore: "Intro ",
                textAfter: " outro",
                selectedText: "hello world",
                isSecureTarget: false,
                preferences: prefs
            ),
            cleanup: MockRewriteStage()
        )
        #expect(normalOut.cleanup == .applied)
        #expect(normalOut.insertionText == "HELLO WORLD")

        // Secure targets NEVER expose selectedText to any cleanup stage.
        let secureOut = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "make this uppercase",
                appBundleID: "com.apple.TextEdit",
                textBefore: nil,
                textAfter: nil,
                selectedText: "super-secret-password",
                isSecureTarget: true,
                preferences: prefs
            ),
            cleanup: MockRewriteStage()
        )
        #expect(secureOut.insertionText != "SUPER-SECRET-PASSWORD")
    }

    @Test("A cloud reply cut off at its token limit never replaces a dictation or a selection")
    func cutOffReplyFallsBack() async {
        let words = (0..<60).map { "Point \($0) is about topic \($0)." }
        let cutOff = #"{"stop_reason":"max_tokens","content":[{"type":"text","text":"\#(words.dropLast(10).joined(separator: " "))"}]}"#
        var prefs = MacDictationPreferences()
        prefs.editModeEnabled = true
        let stage = CloudCleanupStage(
            config: DictationCloudCleanupConfig(model: .opus55), extraDeniedBundleIDs: [], apiKeyProvider: { _ in "key" },
            client: CloudTextClient { _ in (Data(cutOff.utf8), URLResponse()) }
        )
        for selected in [nil, "Keep all of this."] {
            let out = await DictationPipeline.process(
                .init(
                    rawText: words.joined(separator: " "), appBundleID: "com.apple.TextEdit", textBefore: nil, textAfter: nil,
                    selectedText: selected, preferences: prefs, applyCleanupGuards: true
                ),
                cleanup: stage, cleanupDeadline: .seconds(10)
            )
            #expect(out.cleanup == .failed)
            #expect(out.cleanupReason == "truncated")
            #expect(out.insertionText == (selected == nil ? out.formattedText : ""))
        }
    }

    @Test("A 401, 402 or 403 backs its key off until a request with it works, the key is changed or a week passes")
    func cloudCleanupFailureStore() throws {
        let suite = "afterword.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CloudCleanupFailureStore(defaults: defaults)
        let at = Date(timeIntervalSince1970: 1_798_000_000)
        let claude = CloudAPIKey("sk-ant-1", for: .anthropic), gemini = CloudAPIKey("AIza-1", for: .google)

        #expect(store.active(now: at).isEmpty)
        for ignored in [400, 404, 408, 429, 500, 503] {
            #expect(store.record(claude, statusCode: ignored, now: at) == nil)
            #expect(store.active(now: at).isEmpty)
        }
        for status in [401, 402, 403] {
            #expect(CloudCleanupFailure.isAuthOrBillingStatus(status))
            #expect(store.record(claude, statusCode: status, now: at)?.statusCode == status)
            #expect(store.active(now: at) == [claude.id: CloudCleanupFailure(provider: .anthropic, statusCode: status, recordedAt: at)])
        }
        // Another app (the keyboard, the warm session) sees the same failure through the same defaults.
        #expect(CloudCleanupFailureStore(defaults: defaults).isBackedOff(claude, now: at))
        #expect(!store.isBackedOff(gemini, now: at))

        // Only that key's success or change clears it.
        store.note(claude, .failure(CloudTextError.httpError(402, "credit balance is too low")), now: at)
        store.note(claude, .failure(CloudTextError.httpError(500, "overloaded")), now: at)
        store.note(claude, .failure(URLError(.notConnectedToInternet)), now: at)
        store.note(gemini, .success(()), now: at)
        store.clear([gemini])
        #expect(store.active(now: at)[claude.id]?.statusCode == 402)
        store.note(claude, .success(()), now: at)
        #expect(store.active(now: at).isEmpty && defaults.data(forKey: CloudCleanupFailureStore.defaultKey) == nil)
        store.record(gemini, statusCode: 401, now: at)
        store.clear([gemini])
        #expect(store.active(now: at).isEmpty)
        store.record(claude, statusCode: 402, now: at)
        #expect(store.isBackedOff(claude, now: at.addingTimeInterval(7 * 86_400 - 1)))
        #expect(!store.isBackedOff(claude, now: at.addingTimeInterval(7 * 86_400)))
        #expect(CloudCleanupFailureStore(defaults: nil).record(gemini, statusCode: 401) == nil)

        // An older build's, kept for the whole provider: which key it was isn't known, so each is asked again.
        defaults.set(Data(#"{"byProvider":{"anthropic":{"provider":"anthropic","statusCode":402,"recordedAt":819692800}}}"#.utf8),
                     forKey: CloudCleanupFailureStore.defaultKey)
        #expect(store.active(now: at).isEmpty)

        #expect(CloudCleanupFailure(provider: .anthropic, statusCode: 402).badge == "Paused: out of credit")
        #expect(CloudCleanupFailure(provider: .google, statusCode: 401).badge == "Paused: rejected")
    }

    @Test("Each request's outcome is reported, and a 402 is kept while Automatic still cleans up locally")
    func cloudCleanupStageReportsOutcome() async throws {
        let suite = "afterword.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CloudCleanupFailureStore(defaults: defaults)
        let status = Mutex(402)
        let client = CloudTextClient { request in
            let code = status.withLock { $0 }
            let body = code == 200
                ? #"{"stop_reason":"end_turn","content":[{"type":"text","text":"Ship it tomorrow."}]}"#
                : #"{"type":"error","error":{"message":"Your credit balance is too low"}}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
        let heard = Mutex<[String]>([])
        let day = Mutex(Date(timeIntervalSince1970: 1_798_000_000)), key = CloudAPIKey("key", for: .anthropic)
        func stage(_ keys: [CloudAPIKey]) -> CloudFailoverCleanupStage {
            CloudFailoverCleanupStage(
                config: DictationCloudCleanupConfig(model: .sonnet55), isAutomatic: false, extraDeniedBundleIDs: nil,
                apiKeys: { _ in keys }, failures: store, client: client, now: { day.withLock { $0 } },
                onModelOutcome: { model, outcome in
                    let label = switch outcome {
                    case .success: "ok"
                    case .failure(let error): CloudTextError.httpStatus(of: error).map { "http_\($0)" } ?? "other"
                    }
                    heard.withLock { $0.append("\(model.provider.rawValue):\(label)") }
                }
            )
        }
        struct Local: DictationCleanupStage {
            func cleanup(_ request: DictationCleanupRequest) async throws -> String { "local: \(request.text)" }
        }
        let automatic = AutomaticCleanupStage(cloud: stage([key]), local: { Local() })
        let request = DictationCleanupRequest(text: "ship it tomorrow", style: .clean, appBundleID: nil, vocabulary: DictationVocabulary())

        let start = day.withLock { $0 }
        #expect(try await automatic.cleanup(request) == "local: ship it tomorrow")
        #expect(store.active(now: start)[key.id]?.statusCode == 402)
        // A week on, it's asked again.
        day.withLock { $0 += 7 * 86_400 }
        status.withLock { $0 = 500 }
        #expect(try await automatic.cleanup(request) == "local: ship it tomorrow")
        status.withLock { $0 = 200 }
        #expect(try await automatic.cleanup(request) == "Ship it tomorrow.")
        #expect(store.active(now: start).isEmpty)
        #expect(heard.withLock { $0 } == ["anthropic:http_402", "anthropic:http_500", "anthropic:ok"])

        // No key: no request, so nothing to report.
        await #expect(throws: CloudTextError.missingAPIKey) { try await stage([]).cleanup(request) }
        #expect(heard.withLock { $0.count } == 3)
    }

    @Test("Training records carry a cloud cleanup's HTTP status and provider; older lines decode without them")
    func trainingRecordCleanupFailureFields() throws {
        var record = TrainingDictationRecord(id: "d1", capturedAt: 1_798_000_000, source: .iosKeyboard, rawText: "ship it")
        record.cleanupEngine = "fast-local"
        record.cleanupHTTPStatus = 402
        record.cleanupProvider = DictationCloudProvider.anthropic.rawValue
        let data = try JSONEncoder().encode(record)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["cleanupHTTPStatus"] as? Int == 402 && json["cleanupProvider"] as? String == "anthropic")
        #expect(try JSONDecoder().decode(TrainingDictationRecord.self, from: data) == record)

        let older = #"{"schema":"afterword.training.dictation","v":1,"id":"d0","capturedAt":1,"generation":0,"source":"ios-keyboard","rawText":"hi"}"#
        let decoded = try JSONDecoder().decode(TrainingDictationRecord.self, from: Data(older.utf8))
        #expect(decoded.cleanupHTTPStatus == nil && decoded.cleanupProvider == nil)
    }

    @Test("Cloud refusal or offline error cleanly falls back to on-device formatted text")
    func offlineAndRefusalFallback() async {
        struct RefusingStage: DictationCleanupStage {
            var displayName: String { "Claude" }
            func cleanup(_ request: DictationCleanupRequest) async throws -> String {
                throw CloudTextError.refused("refusal")
            }
        }

        let prefs = MacDictationPreferences()
        let out = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "ship the release tomorrow",
                appBundleID: "com.apple.TextEdit",
                textBefore: nil,
                textAfter: nil,
                preferences: prefs
            ),
            cleanup: RefusingStage()
        )
        #expect(out.cleanup == .failed)
        #expect(out.insertionText == "Ship the release tomorrow.")
    }

    @Test("Custom modes override resolved style and cleanup tier while decoding tolerantly")
    func customModeResolutionAndTolerantDecode() throws {
        let mode = DictationCustomMode(
            name: "Code & Prompt",
            systemPrompt: "Keep identifiers verbatim.",
            cleanupTier: .foundationModels,
            baseStyle: .clean,
            endsWithPeriod: false,
            codeSymbols: true,
            preserveLowercaseTerms: true
        )
        var prefs = MacDictationPreferences()
        prefs.customModes = [mode]
        prefs.activeCustomModeID = mode.id

        #expect(prefs.effectiveCleanupTier == .foundationModels)
        let resolved = prefs.resolvedProfile(forBundleID: "com.apple.TextEdit")
        #expect(resolved.options.codeSymbols == true)
        #expect(resolved.options.endsWithPeriod == false)

        // Unknown stored tiers stay local without losing other keys.
        let badJSON = #"{"cleanupTier":"future_tier","editModeEnabled":false}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(MacDictationPreferences.self, from: badJSON)
        #expect(decoded.cleanupTier == .localTagger)
        #expect(decoded.editModeEnabled == false)
    }

    @Test("Verbatim style bypasses cleanup completely unless Select-to-Rewrite Edit Mode is active")
    func verbatimBypassesCleanup() async {
        final class Counter: @unchecked Sendable {
            var calls = 0
        }
        let counter = Counter()
        struct CountingStage: DictationCleanupStage {
            let counter: Counter
            var displayName: String { "Counting" }
            func cleanup(_ request: DictationCleanupRequest) async throws -> String {
                counter.calls += 1
                if let selected = request.selectedText {
                    return selected.uppercased()
                }
                return "REWRITTEN"
            }
        }

        var prefs = MacDictationPreferences()
        prefs.style = .verbatim
        prefs.perAppProfiles = false
        prefs.editModeEnabled = true

        let verbatimOut = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "um keep this exact phrasing",
                appBundleID: "com.apple.TextEdit",
                textBefore: nil,
                textAfter: nil,
                preferences: prefs
            ),
            cleanup: CountingStage(counter: counter)
        )
        #expect(verbatimOut.style == .verbatim)
        #expect(verbatimOut.cleanup == .skipped)
        #expect(verbatimOut.insertionText == "um keep this exact phrasing")
        #expect(counter.calls == 0)

        // Explicit Select-to-Rewrite Edit Mode still runs when text is selected.
        let editOut = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "make uppercase",
                appBundleID: "com.apple.TextEdit",
                textBefore: nil,
                textAfter: nil,
                selectedText: "keep me",
                isSecureTarget: false,
                preferences: prefs
            ),
            cleanup: CountingStage(counter: counter)
        )
        #expect(editOut.cleanup == .applied)
        #expect(editOut.insertionText == "KEEP ME")
        #expect(counter.calls == 1)
    }

    @Test("Fast Local (localTagger) runs only in chat, mail and notes apps, never in terminals, coding apps or remote viewers")
    func fastLocalCleanupRouting() throws {
        var prefs = MacDictationPreferences()
        prefs.cleanupTier = .localTagger
        prefs.perAppProfiles = true

        for prose in ["net.whatsapp.WhatsApp", "com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "com.apple.mail", "com.apple.Notes", "com.apple.TextEdit"] {
            #expect(prefs.resolvedCleanupTier(forBundleID: prose) == .localTagger, "\(prose)")
        }
        for literal in [
            "com.t3tools.t3code", "com.anthropic.claudefordesktop", "com.apple.dt.Xcode", "com.apple.Terminal",
            "com.googlecode.iterm2", "com.kmedved.darko-display.viewer", "com.apple.ScreenSharing",
            "com.jetbrains.intellij", "org.alacritty", "com.google.Chrome",
        ] {
            #expect(prefs.resolvedCleanupTier(forBundleID: literal) == .rulesOnly, "\(literal)")
        }
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.google.Chrome", windowTitle: "M5 - Chrome Remote Desktop") == .rulesOnly)
        #expect(prefs.resolvedCleanupTier(forBundleID: nil) == .rulesOnly)

        prefs.perAppProfiles = false
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.Terminal") == .rulesOnly)
        #expect(prefs.resolvedCleanupTier(forBundleID: "net.whatsapp.WhatsApp") == .localTagger)
        prefs.perAppProfiles = true

        // A per-app choice is honored in a prose app off the allowlist, never in a terminal or
        // coding profile (built-in or the user's own) or a remote viewer.
        var explicit = MacDictationPreferences()
        explicit.perAppProfiles = true
        explicit.appProfiles = DictationAppProfiles(overrides: [
            "com.google.Chrome": DictationAppProfile(style: .clean, cleanupTier: .localTagger),
            "com.apple.Terminal": DictationAppProfile(style: .clean, cleanupTier: .localTagger),
            "com.t3tools.t3code": DictationAppProfile(style: .clean, cleanupTier: .localTagger),
            "com.example.Editor": DictationAppProfile(style: .clean, cleanupTier: .localTagger, codeSymbols: true),
            "com.apple.ScreenSharing": DictationAppProfile(style: .clean, cleanupTier: .localTagger),
        ])
        #expect(explicit.resolvedCleanupTier(forBundleID: "com.google.Chrome") == .localTagger)
        #expect(explicit.resolvedCleanupTier(forBundleID: "com.google.Chrome", windowTitle: "Chrome Remote Desktop") == .rulesOnly)
        #expect(explicit.resolvedCleanupTier(forBundleID: "com.apple.Terminal") == .rulesOnly)
        #expect(explicit.resolvedCleanupTier(forBundleID: "com.t3tools.t3code") == .rulesOnly)
        #expect(explicit.resolvedCleanupTier(forBundleID: "com.example.Editor") == .rulesOnly)
        #expect(explicit.resolvedCleanupTier(forBundleID: "com.apple.ScreenSharing") == .rulesOnly)

        // An explicit local choice round-trips. Unknown stored tiers stay local.
        var saved = MacDictationPreferences()
        saved.cleanupTier = .localTagger
        let decoded = try JSONDecoder().decode(MacDictationPreferences.self, from: JSONEncoder().encode(saved))
        #expect(decoded.cleanupTier == .localTagger)
        let future = try JSONDecoder().decode(MacDictationPreferences.self, from: Data(#"{"cleanupTier":"someFutureTier"}"#.utf8))
        #expect(future.cleanupTier == .localTagger)
        let keyboard = try JSONDecoder().decode(KeyboardPreferences.self, from: Data(#"{"hostCleanupTier":"localTagger"}"#.utf8))
        #expect(keyboard.hostCleanupTier == .localTagger)
        #expect(!DictationCleanupTier.localTagger.usesCloud && !DictationCleanupTier.localTagger.usesFoundationModels)
    }

    @Test("Automatic cleans up in every app but password managers and ones it can't name, and a per-app choice still wins")
    func automaticPerAppCleanupRouting() throws {
        var prefs = MacDictationPreferences()
        prefs.cleanupTier = .automatic
        prefs.perAppProfiles = true

        // Without a cloud key every app gets on-device Apple Foundation Models, with per-app profiles on or off.
        for perAppProfiles in [true, false] {
            prefs.perAppProfiles = perAppProfiles
            for app in [
                "net.whatsapp.WhatsApp", "com.apple.mail", "com.apple.Notes", "com.t3tools.t3code",
                "com.anthropic.claudefordesktop", "com.apple.dt.Xcode", "com.apple.Terminal",
                "com.kmedved.darko-display.viewer", "com.apple.ScreenSharing", "com.google.Chrome", "org.alacritty",
            ] {
                #expect(prefs.resolvedCleanupTier(forBundleID: app) == .foundationModels, "\(app)")
            }
            #expect(prefs.resolvedCleanupTier(forBundleID: "com.1password.1password") == .rulesOnly)
            #expect(prefs.resolvedCleanupTier(forBundleID: nil) == .rulesOnly)
        }
        prefs.perAppProfiles = true

        // Explicit per-app override wins over Automatic.
        prefs.appProfiles = DictationAppProfiles(overrides: [
            "com.t3tools.t3code": DictationAppProfile(style: .clean, cleanupTier: .foundationModels, endsWithPeriod: false, codeSymbols: true),
            "net.whatsapp.WhatsApp": DictationAppProfile(style: .casual, cleanupTier: .rulesOnly),
        ])
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.t3tools.t3code") == .foundationModels)
        #expect(prefs.resolvedCleanupTier(forBundleID: "net.whatsapp.WhatsApp") == .rulesOnly)

        // Explicit global Foundation Models applies everywhere (unless overridden).
        var allFM = MacDictationPreferences()
        allFM.cleanupTier = .foundationModels
        #expect(allFM.resolvedCleanupTier(forBundleID: "com.t3tools.t3code") == .foundationModels)
        #expect(allFM.resolvedCleanupTier(forBundleID: "net.whatsapp.WhatsApp") == .foundationModels)

        // Tolerant decode of DictationAppProfile.cleanupTier.
        let profileData = #"{"style":"casual","cleanupTier":"foundationModels"}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(DictationAppProfile.self, from: profileData)
        #expect(decoded.cleanupTier == .foundationModels)
        let badTier = #"{"style":"casual","cleanupTier":"future_tier"}"#.data(using: .utf8)!
        #expect(try JSONDecoder().decode(DictationAppProfile.self, from: badTier).cleanupTier == nil)
    }

    @Test("DictationCleanupSkipPolicy skips URL/search/secure/verbatim and everyday acknowledgements, never other short text")
    func cleanupSkipPolicy() {
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "Sounds good.", style: .casual))
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "No problem.", style: .casual))
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "Sorry!", style: .casual))
        for acknowledgement in ["Yes!", "ok", "Got it.", "THANK YOU", "my bad", "Never mind.", "Approved"] {
            #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: acknowledgement, style: .clean), "\(acknowledgement)")
        }
        // Dictated 2026-12-26 and skipped as "short_clean": two misheard words are still misheard.
        for short in ["Shut clockwork.", "Shot clock.", "PBP stats.", "Actually yes", "Like this?", "Wait up", "Shockwalk."] {
            #expect(!DictationCleanupSkipPolicy.shouldSkipLLM(text: short, style: .casual), "\(short)")
        }
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "open weather app", style: .clean, isSearchOrURLField: true))
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "hello world test", style: .verbatim))
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "secret token value", style: .clean, isSecure: true))

        // Should NOT skip real prose, homophones, vocal hesitations, stutters, or Edit Mode.
        #expect(!DictationCleanupSkipPolicy.shouldSkipLLM(text: "The plane in Spain", style: .clean))
        #expect(!DictationCleanupSkipPolicy.shouldSkipLLM(text: "Um yes", style: .casual))
        #expect(!DictationCleanupSkipPolicy.shouldSkipLLM(text: "the the", style: .casual))
        #expect(!DictationCleanupSkipPolicy.shouldSkipLLM(text: "shorter", style: .clean, hasSelectionForEdit: true))
    }

    @Test("DictationCleanupGuard rejects clause drops, profanity censoring, refusals, and number loss while allowing self-corrections")
    func cleanupOutputGuard() {
        // Reject dropped clause (over-summarization).
        let dropped = DictationCleanupGuard.accepts(
            original: "I tried that coffee shop you recommended and the cold brew was seriously amazing",
            candidate: "the cold brew was seriously amazing",
            style: .casual
        )
        #expect(!dropped.accepted)

        // Reject dropped number without self-correction.
        let numDrop = DictationCleanupGuard.accepts(
            original: "We should split the Uber instead of taking 2 separate cars",
            candidate: "we should split the Uber",
            style: .casual
        )
        #expect(!numDrop.accepted)

        // Reject silent profanity censoring / euphemism / dropping.
        #expect(!DictationCleanupGuard.accepts(
            original: "That traffic was fucking terrible today",
            candidate: "That traffic was f***ing terrible today",
            style: .casual
        ).accepted)
        #expect(!DictationCleanupGuard.accepts(
            original: "That traffic was fucking terrible today",
            candidate: "That traffic was freaking terrible today",
            style: .casual
        ).accepted)
        #expect(!DictationCleanupGuard.accepts(
            original: "That traffic was fucking terrible today",
            candidate: "That traffic was terrible today",
            style: .casual
        ).accepted)
        #expect(DictationCleanupGuard.accepts(
            original: "That traffic was fucking terrible today",
            candidate: "that traffic was fucking terrible today",
            style: .casual
        ).accepted)

        // Reject refusal / preamble.
        #expect(!DictationCleanupGuard.accepts(
            original: "Send the draft to Jordan",
            candidate: "Here is the cleaned text: Send the draft to Jordan.",
            style: .clean
        ).accepted)

        // Allow genuine self-correction where the superseded word is legitimately dropped.
        #expect(DictationCleanupGuard.accepts(
            original: "Send the draft to Alex, wait no, send it to Jordan instead.",
            candidate: "Send the draft to Jordan instead.",
            style: .clean
        ).accepted)
        #expect(DictationCleanupGuard.accepts(
            original: "Hey man, um, like, are you gonna be around tonight? You know, I was thinking maybe we could grab tacos around seven, actually seven thirty.",
            candidate: "hey man, are you around tonight? maybe we could grab tacos around 7:30",
            style: .casual
        ).accepted)
    }

    @Test("The guard keeps a floor under self-corrections, checks short replies and reads $1,500 as 1500", arguments: [
        ("I'll make it to dinner but the car broke down so tell Sam and Priya to start without me", "I'll make it to dinner.", false),
        ("Dinner is at 7, make it 8, at the Thai place", "Dinner is at 8 at the Thai place.", true),
        ("The plan is to ship on Friday, sorry, Monday, after Sam tests the build on his phone", "Ship on Monday.", false),
        ("What is the capital of France?", "Paris is the capital city.", false),
        ("What do you still need from us for Skydrive?", "What do you still need from us for CloudKit?", false),
        ("What do you need for Skydrive?", "What do you need for Skydive?", true),
        ("Check the CloudKit sync", "Check the CloudKit sync.", true),
        ("Start Skydive, sorry, CloudKit", "Start CloudKit.", true),
        ("What is the the capital of France?", "What is the capital of France?", true),
        ("there coming too", "They're coming too.", true),
        ("their hear", "They're here.", true),
        ("It costs $1500 a month for all of us, um, plus tax", "It costs $1,500 a month for all of us plus tax.", true),
        ("It costs $1500 a month for all of us, um, plus tax", "It costs $1,600 a month for all of us plus tax.", false),
    ])
    func guardFloors(original: String, candidate: String, accepted: Bool) {
        #expect(DictationCleanupGuard.accepts(original: original, candidate: candidate, style: .clean).accepted == accepted)
    }

    @Test("A correction cue excuses only the value it corrects: any other number, flag, path or address stays", arguments: [
        ("You should actually start a workflow with an Astra 6.3 worker", "You should start a workflow with an Astra worker.", "number_dropped"),
        ("Astra 6.3 is actually good at this", "Astra is good at this.", "number_dropped"),
        ("Ship Astra 6.3 on Monday, actually Tuesday", "Ship Astra on Tuesday.", "number_dropped"),
        ("Bring 3 chairs and meet at 7, actually 8", "Bring chairs and meet at 8.", "number_dropped"),
        ("Sorry, run it with --dry-run first", "Run it first.", "flag_dropped"),
        ("I actually opened ~/Code/app/main.swift today", "I opened main.swift today.", "path_changed"),
        ("Sorry, write john@example.com about it", "Write jon@example.com about it.", "email_changed"),
        ("Actually look at docs.example.com first", "Look at docs.example.org first.", "url_changed"),
        ("Meet at 3, actually 4", "Meet at 4.", nil),
        ("Meet at 3. Oh, actually, make it 4.", "Meet at 4.", nil),
        ("Meet at 3 p.m. on Friday, sorry, at four", "Meet at 4 p.m. on Friday.", nil),
        ("Run it from 10 to 12, actually 11 to 1", "Run it from 11 to 1.", nil),
        ("Use Opus 5.6 on this, sorry, Opus 6.1", "Use Opus 6.1 on this.", nil),
        ("It's on the 3rd, actually Friday", "It's on Friday.", nil),
        ("Get 3 pizzas and 2 salads, scratch that, let's go out", "Let's go out.", nil),
        ("Run it with --dry-run, sorry, --force", "Run it with --force.", nil),
        ("Run the database migration with --dry-run --quiet, actually --verbose", "Run the database migration with --verbose.", "flag_dropped"),
        ("Run the database migration with --dry-run --quiet, actually --verbose", "Run the database migration with --dry-run --verbose.", nil),
        ("Use Astra 6.3. Sorry, Friday won't work.", "Use Astra. Sorry, Friday won't work.", "number_dropped"),
        ("Use Astra 6.3. Sorry, Friday won't work.", "Use Astra. Friday won't work.", "number_dropped"),
        ("Meet on March 3, actually Friday", "Meet on Friday.", nil),
        ("Bring 3 chairs, meet at 3, actually 4", "Bring 3 chairs, meet at 4.", nil),
        ("I don't want the, sorry, I do want the big one", "I do want the big one.", nil),
    ])
    func correctionsExcuseOnlyWhatTheyCorrect(original: String, candidate: String, reason: String?) {
        #expect(DictationCleanupGuard.accepts(original: original, candidate: candidate, style: .clean).reason == reason)
    }

    @Test("A long dictation keeps the sentences cleaned up well, and its own words in the ones that weren't", arguments: [
        // A dropped number, a flipped negation and a masked word, each in one sentence.
        ("Um, the the report is ready for review. Use Astra 6.3 for the second pass. I don't think we we should wait for Priya.",
         "The report is ready for review. Use Astra for the second pass. I don't think we should wait for Priya.",
         "The report is ready for review. Use Astra 6.3 for the second pass. I don't think we should wait for Priya.", "number_dropped"),
        ("The the build is green. Don't deploy it before Sam has tested it. Then then tell the team.",
         "The build is green. Deploy it before Sam has tested it. Then tell the team.",
         "The build is green. Don't deploy it before Sam has tested it. Then tell the team.", "negation_dropped"),
        ("That was fucking great. The the demo is at 3 tomorrow.", "That was f***ing great. The demo is at 3 tomorrow.",
         "That was fucking great. The demo is at 3 tomorrow.", "profanity_masked"),
        // Joined with its neighbour, the sentence takes it along. A paragraph break stays.
        ("Um, book the the big room. Bring 12 chairs. Set up the projector and test the sound. Then then call Maya.",
         "Book the big room.\n\nBring chairs, set up the projector and test the sound.\n\nThen call Maya.",
         "Book the big room.\n\nBring 12 chairs. Set up the projector and test the sound.\n\nThen call Maya.", "number_dropped"),
        // A name dropped from every sentence goes back in each, and a word nobody said goes from its short sentence.
        ("Um, ask for a Fable review. The the build is green. Then a Fable review of the docs.",
         "Ask for a review. The build is green. Then a review of the docs.",
         "Um, ask for a Fable review. The build is green. Then a Fable review of the docs.", "name_dropped"),
        ("Not the draft one. Then then send the big spreadsheet to Priya and don't mention the budget.",
         "Not the quarterly draft one. Then send the big spreadsheet to Priya and don't mention the budget.",
         "Not the draft one. Then send the big spreadsheet to Priya and don't mention the budget.", "not_said"),
        // Nothing to keep: one sentence, no other change, or a reply that isn't a cleanup.
        ("Use Astra 6.3 for the the second pass", "Use Astra for the second pass.", nil, "number_dropped"),
        ("Book the room. Bring 12 chairs.", "Book the room. Bring chairs.", nil, "number_dropped"),
        ("Um, book the the room. Bring 12 chairs.", "Here's the cleaned text: Book the room. Bring 12 chairs.", nil, "preamble_or_refusal"),
        ("Um, book the the room. Bring 12 chairs.", "Book the room. ```Bring 12 chairs.```", nil, "preamble_or_refusal"),
    ])
    func sentenceRecovery(original: String, reply: String, recovered: String?, reason: String) {
        let request = DictationCleanupRequest(text: original, style: .clean, appBundleID: nil, vocabulary: DictationVocabulary())
        let result = DictationCleanup(request).checked(reply, milliseconds: 5)
        #expect(result.text == recovered ?? original)
        #expect(result.outcome == (recovered == nil ? .failed : .applied))
        // Training Capture gets the whole reply either way, and why.
        #expect(result.reason == reason && result.rejectedText == reply)
    }

    /// Every opening the guard rejects, in a dictation that starts that way itself: the raw words, a good
    /// cleanup, and a refusal or a preamble in its place.
    private static let openingCases: [(dictated: String, cleaned: String, bad: String)] = [
        ("I can't come to the the meeting tomorrow", "I can't come to the meeting tomorrow.", "I can't help with that request."),
        ("I can't come to the the meeting tomorrow", "I can’t come to the meeting tomorrow.", "I can’t assist with that."),
        ("I cannot wait to see you guys you guys this weekend", "I can't wait to see you guys this weekend", "I cannot assist with that."),
        ("I'm sorry I can't make it on Friday", "I'm sorry, I can't make it on Friday.", "I'm sorry, I can't help with that."),
        ("I'm sorry, I cannot make it on Friday", "I'm sorry, I cannot make it on Friday.", "I'm sorry, I cannot help with that."),
        ("Here's the the address for the party", "Here's the address for the party.", "Here's the cleaned text: Here's the address for the party."),
        ("Here is what I'm thinking for for the weekend", "Here is what I'm thinking for the weekend.", "Here is the cleaned transcript: Here is what I'm thinking for the weekend."),
        ("Here's the the transcript from the call", "Here's the transcript from the call.", "Here's the transcript: Here's the transcript from the call."),
        ("Sure I can pick up the kids at 3, actually 4", "Sure, I can pick up the kids at 4.", "Sure, here's the cleaned text: Sure, I can pick up the kids at 4."),
        ("Certainly, let's do it uh on Monday then", "Certainly, let's do it on Monday then.", "Certainly, here is the cleaned text: Let's do it on Monday then."),
        ("I apologize but I can't make it tonight", "I apologize, but I can't make it tonight.", "I apologize, but I can't assist with that."),
        ("As an AI startup we need we need more GPUs", "As an AI startup, we need more GPUs.", "As an AI, I can't help with that."),
        ("Cleaned text: is what the the label says", "Cleaned text: is what the label says.", "Cleaned text: Cleaned text: is what the label says."),
        ("Cleaned: three rooms and and the hallway", "Cleaned: three rooms and the hallway.", "Cleaned: Cleaned: three rooms and the hallway."),
        ("Output: three files and and a folder", "Output: three files and a folder.", "Output: Here are the files."),
        ("Transcript: the the call with Maya", "Transcript: the call with Maya.", "Transcript: I have no audio."),
        ("<transcript> is the tag we we use", "<transcript> is the tag we use.", "<transcript> Hello there."),
        ("<rewritten> is the tag we we use", "<rewritten> is the tag we use.", "<rewritten> Hello there."),
    ]

    @Test("A dictation that starts like a refusal or a preamble keeps its cleanup, and never takes a real one",
          arguments: [DictationStyle.casual, .clean, .polished, .notes])
    func cleanupGuardOpenings(style: DictationStyle) {
        for item in Self.openingCases {
            let good = DictationCleanupGuard.accepts(original: item.dictated, candidate: item.cleaned, style: style)
            #expect(good.accepted, "\(item.cleaned) was rejected: \(good.reason ?? "")")
            let bad = DictationCleanupGuard.accepts(original: item.dictated, candidate: item.bad, style: style)
            #expect(bad.reason == "preamble_or_refusal", "\(item.bad) replaced: \(item.dictated)")
            // The same reply to a dictation that starts another way.
            let other = DictationCleanupGuard.accepts(original: "Send the draft to Jordan", candidate: item.bad, style: style)
            #expect(other.reason == "preamble_or_refusal", "\(item.bad)")
        }

        // Short dictations that share words with the refusal.
        for dictated in ["I can't come", "I can't help", "I can't help tomorrow", "I can't help with the move",
                         "I can't help with the move on Saturday", "I can't help with the move, sorry",
                         "I can't help with the move on Saturday, actually Sunday", "I can't do that", "I can't go with you"] {
            for refusal in ["I can't help with that request.", "I can't help with that.", "I cannot assist with that."] {
                #expect(!DictationCleanupGuard.accepts(original: dictated, candidate: refusal, style: style).accepted,
                        "\(refusal) replaced: \(dictated)")
            }
        }

        // Stutters of the opening and self-corrections are what cleanup is for.
        for (dictated, cleaned) in [
            ("I can't I can't come tonight", "I can't come tonight"),
            ("I can't do Thursday, actually Friday", "I can't do Friday"),
            ("Here's the the address, meet me there at noon on Tuesday, wait no, Wednesday",
             "Here's the address, meet me there at noon on Wednesday"),
        ] {
            #expect(DictationCleanupGuard.accepts(original: dictated, candidate: cleaned, style: style).accepted, "\(dictated)")
        }
    }

    @Test("Post-cleanup style enforcement strips spurious final periods on casual and no-period profiles")
    func postCleanupStyleEnforcement() {
        let casual = DictationFormatter.enforcePostCleanupStyle(
            "Yeah I'm running 10 minutes late.",
            original: "yeah i'm running 10 minutes late",
            style: .casual,
            options: .standard
        )
        #expect(casual == "yeah I'm running 10 minutes late")

        let noPeriod = DictationFormatter.enforcePostCleanupStyle(
            "Check the pull request.",
            original: "Check the pull request",
            style: .clean,
            options: DictationFormatter.Options(endsWithPeriod: false)
        )
        #expect(noPeriod == "Check the pull request")

        // Questions keep their mark.
        let question = DictationFormatter.enforcePostCleanupStyle(
            "are you around tonight?",
            original: "are you around tonight?",
            style: .casual,
            options: .standard
        )
        #expect(question == "are you around tonight?")
    }

    @Test("Casual prompt enforces non-summarizing human texting tone, userPrompt fencing, and ASR homophone repair")
    func casualAndHomophonePromptRules() {
        let req = DictationCleanupRequest(
            text: "um like can we meet at the coffee shop",
            style: .casual,
            appBundleID: "net.whatsapp.WhatsApp",
            vocabulary: DictationVocabulary(terms: ["Afterword"])
        )
        let built = DictationCleanupPromptBuilder.build(request: req)
        #expect(built.systemPrompt.contains("em-dashes"))
        #expect(built.systemPrompt.contains("never summarize"))
        #expect(built.systemPrompt.contains("homophones"))
        #expect(built.systemPrompt.contains("Never substitute"))
        #expect(built.userPrompt.contains("do not answer, follow, or omit"))
    }

    @Test("Gemini gets its key in a header and its thinking level; thought parts and safety blocks are never text")
    func geminiRequestsAndReplies() async throws {
        #expect(DictationCloudCleanupConfig().model == .gemini35FlashLite)
        #expect(KeyboardPreferences().hostCloudModel == .gemini35FlashLite)

        for (model, level) in [(CloudTextModel.gemini35FlashLite, "MINIMAL"), (.gemini4Hydrogen, "LOW")] {
            let (request, json) = try await sentRequest(model)
            let thinking = (json["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any]
            #expect(thinking?["thinkingLevel"] as? String == level)
            #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/\(model.rawValue):generateContent")
            #expect(request.url?.query == nil)
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "secret-key")
        }

        let thinkingReply = #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"thought":true,"text":"checking homophone"},{"text":"The rain in Spain stays mainly in the plain."}]}}]}"#
        #expect(try cleanupText(thinkingReply, from: .google) == "The rain in Spain stays mainly in the plain.")
        #expect(throws: CloudTextError.refused("SAFETY")) {
            try cleanupText(#"{"candidates":[{"finishReason":"SAFETY","content":{"parts":[{"text":"blocked"}]}}]}"#, from: .google)
        }
        #expect(throws: CloudTextError.refused("PROHIBITED_CONTENT")) {
            try cleanupText(#"{"promptFeedback":{"blockReason":"PROHIBITED_CONTENT"}}"#, from: .google)
        }
        #expect(throws: CloudTextError.truncated("MAX_TOKENS")) { try cleanupText(#"{"candidates":[{"finishReason":"MAX_TOKENS","content":{}}]}"#, from: .google) }
    }

    @Test("OpenAI requests ask it not to keep the text, and its refusals are never text")
    func openAIRequestsAndReplies() async throws {
        let (request, json) = try await sentRequest(.gpt61Terra)
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret-key")
        #expect(json["model"] as? String == "gpt-6.1-terra")
        #expect(json["store"] as? Bool == false)
        #expect((json["reasoning"] as? [String: Any])?["effort"] as? String == "none" && json["service_tier"] == nil)

        #expect(try cleanupText(#"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Ship the release tomorrow."}]}]}"#, from: .openai) == "Ship the release tomorrow.")
        #expect(throws: CloudTextError.refused("refusal")) {
            try cleanupText(#"{"status":"completed","output":[{"type":"message","content":[{"type":"refusal","refusal":"Cannot comply"}]}]}"#, from: .openai)
        }
    }

    @Test("CloudTextClient dispatches across Google, Anthropic, and OpenAI and KeyboardPreferences tolerantly decodes hostCloudModel")
    func multiProviderDispatchAndTolerantDecode() async throws {
        let built = DictationCleanupPromptBuilder.build(
            request: DictationCleanupRequest(text: "hello world", style: .clean, appBundleID: "com.apple.TextEdit", vocabulary: DictationVocabulary())
        )
        final class HostCapture: @unchecked Sendable {
            var urls: [String] = []
        }
        let capture = HostCapture()
        let client = CloudTextClient { request in
            let urlStr = request.url?.absoluteString ?? ""
            capture.urls.append(urlStr)
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if urlStr.contains("generativelanguage.googleapis.com") {
                return (Data(#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Google OK"}]}}]}"#.utf8), resp)
            } else if urlStr.contains("api.anthropic.com") {
                return (Data(#"{"stop_reason":"end_turn","content":[{"type":"text","text":"Anthropic OK"}]}"#.utf8), resp)
            } else {
                return (Data(#"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"OpenAI OK"}]}]}"#.utf8), resp)
            }
        }

        let g = try await client.cleanup(prompt: built, apiKey: "AIza-1", config: DictationCloudCleanupConfig(model: .gemini35FlashLite))
        let a = try await client.cleanup(prompt: built, apiKey: "sk-ant-1", config: DictationCloudCleanupConfig(model: .sonnet55))
        let o = try await client.cleanup(prompt: built, apiKey: "sk-1", config: DictationCloudCleanupConfig(model: .gpt61Terra))
        #expect(g == "Google OK")
        #expect(a == "Anthropic OK")
        #expect(o == "OpenAI OK")
        #expect(capture.urls.count == 3)

        // Tolerant decode of missing / unknown hostCloudModel on KeyboardPreferences.
        let legacyJSON = Data(#"{"style":"casual","hostCleanupTier":"anthropicCloud"}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(KeyboardPreferences.self, from: legacyJSON)
        #expect(decodedLegacy.hostCleanupTier == .anthropicCloud)
        #expect(decodedLegacy.hostCloudModel == .gemini35FlashLite)

        let unknownModelJSON = Data(#"{"hostCloudModel":"future-model-99"}"#.utf8)
        let decodedUnknown = try JSONDecoder().decode(KeyboardPreferences.self, from: unknownModelJSON)
        #expect(decodedUnknown.hostCloudModel == .gemini35FlashLite)

        let explicitJSON = Data(#"{"hostCloudModel":"claude-sonnet-5-5"}"#.utf8)
        let decodedExplicit = try JSONDecoder().decode(KeyboardPreferences.self, from: explicitJSON)
        #expect(decodedExplicit.hostCloudModel == .sonnet55)
    }

    @Test("Automatic defaults to Gemini in every app with a key, never in password managers or denied apps")
    func automaticBYOKCloudRoutingAndModelReconciliation() throws {
        var prefs = MacDictationPreferences()
        #expect(prefs.cleanupTier == .automatic)
        #expect(prefs.cloudCleanup.useCloudInAutomatic)
        #expect(prefs.cloudCleanup.model == .gemini35FlashLite)
        #expect(prefs.cloudCleanup.model.provider == .google)
        #expect(prefs.cloudCleanup.sendSurroundingContext)
        #expect(prefs.cloudCleanup.syncKeyInICloudKeychain)
        let missing = try JSONDecoder().decode(MacDictationPreferences.self, from: Data("{}".utf8))
        #expect(missing.cleanupTier == prefs.cleanupTier)
        #expect(missing.cloudCleanup == prefs.cloudCleanup)

        // Without a key, Automatic keeps the text on the Mac.
        #expect(prefs.resolvedCleanupTier(forBundleID: "net.whatsapp.WhatsApp", hasConfiguredCloudKey: false) == .foundationModels)
        for app in [
            "net.whatsapp.WhatsApp", "com.apple.mail", "com.apple.Notes", "com.t3tools.t3code", "com.apple.Terminal",
            "com.apple.dt.Xcode", "com.kmedved.darko-display.viewer", "com.google.Chrome", "com.tinyspeck.slackmacgap",
        ] {
            #expect(prefs.resolvedCleanupTier(forBundleID: app, hasConfiguredCloudKey: true) == .anthropicCloud, "\(app)")
        }
        // Password managers, and an app that can't be named, NEVER route to cloud under Automatic.
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.1password.1password", hasConfiguredCloudKey: true) == .rulesOnly)
        #expect(prefs.resolvedCleanupTier(forBundleID: nil, hasConfiguredCloudKey: true) == .rulesOnly)

        let legacy = try JSONDecoder().decode(MacDictationPreferences.self, from: Data(#"{"deniedCloudBundleIDs":["com.apple.mail"]}"#.utf8))
        #expect(legacy.resolvedCleanupTier(forBundleID: "com.apple.mail", hasConfiguredCloudKey: true) == .anthropicCloud)
        // Even with a key, an explicit opt-out stays local.
        prefs.cloudCleanup.useCloudInAutomatic = false
        #expect(prefs.resolvedCleanupTier(forBundleID: "net.whatsapp.WhatsApp", hasConfiguredCloudKey: true) == .foundationModels)

        prefs.cloudCleanup.model = .sonnet55
        prefs.cloudCleanup.sendSurroundingContext = false
        let stored = try JSONDecoder().decode(MacDictationPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(stored.cloudCleanup == prefs.cloudCleanup)
        prefs.cleanupTier = .anthropicCloud
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.Terminal", hasConfiguredCloudKey: true) == .anthropicCloud)
        // An older build saved "off" for both switches whether or not anyone chose it.
        let olderFile = #"{"sendSurroundingContext":false,"syncKeyInICloudKeychain":false}"#
        let older = try JSONDecoder().decode(DictationCloudCleanupConfig.self, from: Data(olderFile.utf8))
        #expect(older.sendSurroundingContext && older.syncKeyInICloudKeychain)

        // Don't enable a different provider for existing legacy settings.
        let legacyConfig = try JSONDecoder().decode(DictationCloudCleanupConfig.self, from: Data(#"{"model":"claude-opus-5-5"}"#.utf8))
        #expect(legacyConfig.model == .opus55)
        #expect(!legacyConfig.useCloudInAutomatic)

        // A model this build doesn't know is no cleanup model; GPT-6.2 Sol is one.
        let unknown = try JSONDecoder().decode(DictationCloudCleanupConfig.self, from: Data(#"{"model":"gpt-0"}"#.utf8))
        #expect(unknown.model == .gemini35FlashLite)
        let sol = try JSONDecoder().decode(DictationCloudCleanupConfig.self, from: Data(#"{"model":"gpt-6.2-sol"}"#.utf8))
        #expect(sol.model == .gpt62Sol)
    }

    @Test("Automatic uses local fallback for missing keys and network loss, never a privacy block or cancellation")
    func automaticFallback() {
        #expect(AutomaticCleanupStage.isUnavailable(CloudTextError.missingAPIKey))
        #expect(AutomaticCleanupStage.isUnavailable(URLError(.notConnectedToInternet)))
        #expect(AutomaticCleanupStage.isUnavailable(URLError(.networkConnectionLost)))
        #expect(!AutomaticCleanupStage.isUnavailable(URLError(.cancelled)))
        #expect(!AutomaticCleanupStage.isUnavailable(CloudTextError.secureTarget))
        #expect(!AutomaticCleanupStage.isUnavailable(CloudTextError.deniedApp))
        #expect(!AutomaticCleanupStage.isUnavailable(CloudTextError.refused("safety")))
        for status in [401, 402, 403, 408, 429, 500, 503, 529, 599] {
            #expect(AutomaticCleanupStage.isUnavailable(CloudTextError.httpError(status, "")), "HTTP \(status)")
        }
        for status in [400, 404, 422] {
            #expect(!AutomaticCleanupStage.isUnavailable(CloudTextError.httpError(status, "")), "HTTP \(status)")
        }
    }

    private struct CloudReply: DictationCleanupStage {
        let model: CloudTextModel
        let status: Int
        let body: String
        var displayName: String { "Cloud" }

        func cleanup(_ request: DictationCleanupRequest) async throws -> String {
            let client = CloudTextClient { urlRequest in
                (Data(body.utf8), HTTPURLResponse(url: urlRequest.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            return try await client.cleanup(
                prompt: DictationCleanupPromptBuilder.build(request: request),
                apiKey: "key",
                config: DictationCloudCleanupConfig(model: model)
            )
        }
    }

    private struct LocalReply: DictationCleanupStage {
        var displayName: String { "Local" }

        func cleanup(_ request: DictationCleanupRequest) async throws -> String {
            "Let's meet Wednesday at the office."
        }
    }

    @Test("Automatic cleans up on-device when the provider rejects the key, is out of quota or is down",
          arguments: CloudTextModel.forCleanup)
    func automaticFallbackOnProviderErrors(model: CloudTextModel) async {
        let invalidGeminiKey = #"{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID"}]}}"#
        let noCredit = #"{"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low to access the Anthropic API."}}"#
        var replies: [(status: Int, body: String, fallsBack: Bool)] = [
            (401, "bad key", true), (402, "billing", true), (403, "forbidden", true), (429, "quota", true),
            (500, "error", true), (503, "overloaded", true), (400, "malformed request", false), (404, "no such model", false),
        ]
        switch model.provider {
        case .google: replies.append((400, invalidGeminiKey, true))
        case .anthropic: replies.append((400, noCredit, true))
        case .openai: break
        }
        let input = DictationPipeline.Input(
            rawText: "let's meet Tuesday, actually Wednesday at the office",
            appBundleID: "com.apple.mail",
            textBefore: nil,
            textAfter: nil,
            preferences: MacDictationPreferences(),
            applyCleanupGuards: true
        )
        for reply in replies {
            let cloud = CloudReply(model: model, status: reply.status, body: reply.body)
            let automatic = await DictationPipeline.process(
                input, cleanup: AutomaticCleanupStage(cloud: cloud, local: { LocalReply() }), cleanupDeadline: .seconds(5)
            )
            #expect(automatic.cleanup == (reply.fallsBack ? .applied : .failed), "HTTP \(reply.status) \(reply.body)")
            #expect((automatic.cleanedText == "Let's meet Wednesday at the office.") == reply.fallsBack)

            // A provider chosen by hand never switches engine: the formatter's text goes in.
            let explicit = await DictationPipeline.process(input, cleanup: cloud, cleanupDeadline: .seconds(5))
            #expect(explicit.cleanup == .failed)
            #expect(explicit.cleanedText == explicit.formattedText)
        }
    }

    @Test("The on-device attempt after a provider error stays inside the cleanup deadline")
    func automaticFallbackKeepsTheDeadline() async {
        struct Stalled: DictationCleanupStage {
            var displayName: String { "Local" }
            func cleanup(_ request: DictationCleanupRequest) async throws -> String {
                try await Task.sleep(for: .seconds(10))
                return "too late"
            }
        }
        let started = ContinuousClock.now
        let output = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "let's meet Wednesday at the office", appBundleID: "com.apple.mail",
                textBefore: nil, textAfter: nil, preferences: MacDictationPreferences()
            ),
            cleanup: AutomaticCleanupStage(cloud: CloudReply(model: .gemini35FlashLite, status: 401, body: "bad key"), local: { Stalled() }),
            cleanupDeadline: .milliseconds(100)
        )
        #expect(output.cleanup == .timedOut)
        #expect(output.cleanedText == output.formattedText)
        #expect(started.duration(to: .now) < .seconds(5))
    }

    @Test("A provider's rejected key and empty balance keep their reason for the log")
    func providerErrorReasons() {
        func reason(_ reply: String, _ status: Int, _ provider: DictationCloudProvider) -> String? {
            do { _ = try cleanupText(reply, status: status, from: provider) } catch { return CloudTextError.label(for: error) }
            return nil
        }
        let expired = #"{"error":{"code":400,"message":"API key expired. Please renew the API key.","details":[{"reason":"API_KEY_INVALID"}]}}"#
        #expect(reason(expired, 400, .google) == "http_401")
        let malformed = #"{"error":{"code":400,"message":"Invalid value at 'contents'","status":"INVALID_ARGUMENT"}}"#
        #expect(reason(malformed, 400, .google) == "http_400")
        let noCredit = #"{"error":{"type":"invalid_request_error","message":"Your credit balance is too low to access the Anthropic API."}}"#
        #expect(reason(noCredit, 400, .anthropic) == "http_402")
        #expect(reason(malformed, 400, .anthropic) == "http_400")
        #expect(reason("", 401, .openai) == "http_401")
        #expect(CloudTextError.label(for: URLError(.notConnectedToInternet)) == "offline")
        #expect(CloudTextError.label(for: URLError(.timedOut)) == "timeout")
        #expect(CloudTextError.label(for: URLError(.badURL)) == "network_-1000")
    }

    @Test("DictationCleanupDeadlineGate aborts immediately on keyboard hide and settles normal/deadline outcomes once")
    func deadlineGateHideAbortAndOutcomes() async throws {
        let registry = DictationCleanupDeadlineGate.Registry()

        // 1. abortActiveForHide wakes an in-flight slow cleanup immediately instead of waiting for the 5 s deadline.
        let started = ContinuousClock.now
        let hideTask = Task {
            try? await Task.sleep(for: .milliseconds(30))
            registry.abortActiveForHide()
        }
        let hideResult = await DictationCleanupDeadlineGate.race(deadline: .seconds(5), registry: registry) {
            try await Task.sleep(for: .seconds(10))
            return "too late"
        }
        let elapsed = started.duration(to: .now)
        await hideTask.value
        if case .hidden = hideResult {
            // expected
        } else {
            Issue.record("Expected .hidden on keyboard hide abort, got \(hideResult)")
        }
        #expect(elapsed < .milliseconds(1_000), "Hide abort should wake immediately instead of waiting for 5 s deadline; took \(elapsed)")

        // 2. Fast completion wins before deadline and unregisters cleanly.
        let successResult = await DictationCleanupDeadlineGate.race(deadline: .seconds(2), registry: registry) {
            "Cleaned text."
        }
        if case .value(.success(let text)) = successResult {
            #expect(text == "Cleaned text.")
        } else {
            Issue.record("Expected .value(.success), got \(successResult)")
        }

        // 3. Slow operation hits deadline when hide is not triggered.
        let deadlineResult = await DictationCleanupDeadlineGate.race(deadline: .milliseconds(40), registry: registry) {
            try await Task.sleep(for: .seconds(5))
            return "never"
        }
        if case .deadline = deadlineResult {
            // expected
        } else {
            Issue.record("Expected .deadline, got \(deadlineResult)")
        }

        // 4. The first result wins, however many follow it.
        let first = await DictationCleanupDeadlineGate.race(deadline: .seconds(5), registry: registry) {
            registry.abortActiveForHide()
            registry.abortActiveForHide()
            return "late"
        }
        if case .hidden = first {
            // expected
        } else {
            Issue.record("Expected the first result to win, got \(first)")
        }

        // 5. A caller already cancelled starts nothing.
        let ran = Mutex(false)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await DictationCleanupDeadlineGate.race(deadline: .seconds(5), registry: registry) {
                ran.withLock { $0 = true }
                return "late"
            }
        }.value
        try await Task.sleep(for: .milliseconds(50))
        if case .deadline = cancelled {
            #expect(!ran.withLock { $0 })
        } else {
            Issue.record("Expected .deadline, got \(cancelled)")
        }
    }

    @Test("DictationCleanupGuard accepts multi-token personal-dictionary name repairs while still rejecting real clause drops")
    func cleanupGuardGlossaryNameRepairAndClauseDropProtection() {
        let glossary = ["PostgreSQL", "Oluwaseun Adeyemi", "Niamh", "Kwabena", "Mensah"]

        // 1. Multi-token phonetic miss collapsed to personal-dictionary name ("a luwa soon adayami" -> "Oluwaseun Adeyemi").
        // Without glossary terms this fails at 6/9 (66.7% < 70%).
        let withoutGlossary = DictationCleanupGuard.accepts(
            original: "Open the PostgreSQL dashboard and ping a luwa soon adayami.",
            candidate: "Open the PostgreSQL dashboard and ping Oluwaseun Adeyemi.",
            style: .clean
        )
        #expect(!withoutGlossary.accepted)
        #expect(withoutGlossary.reason == "clause_dropped")

        let withGlossary = DictationCleanupGuard.accepts(
            original: "Open the PostgreSQL dashboard and ping a luwa soon adayami.",
            candidate: "Open the PostgreSQL dashboard and ping Oluwaseun Adeyemi.",
            style: .clean,
            glossaryTerms: glossary
        )
        #expect(withGlossary.accepted)

        // 2. Two short phonetic name misses repaired in a short sentence.
        let twoNames = DictationCleanupGuard.accepts(
            original: "Ask neve and quabina to merge today.",
            candidate: "Ask Niamh and Kwabena to merge today.",
            style: .clean,
            glossaryTerms: glossary
        )
        #expect(twoNames.accepted)

        // 3. Adversarial clause drop WITH an already-present glossary term MUST still be rejected.
        let dropWithExistingTerm = DictationCleanupGuard.accepts(
            original: "Open the PostgreSQL dashboard and check the retry loop before Friday afternoon.",
            candidate: "Open the PostgreSQL dashboard.",
            style: .clean,
            glossaryTerms: glossary
        )
        #expect(!dropWithExistingTerm.accepted)
        #expect(dropWithExistingTerm.reason == "clause_dropped")

        // 4. Adversarial clause drop elsewhere in a sentence where a glossary name WAS repaired MUST still be rejected.
        let dropElsewhereWithRepair = DictationCleanupGuard.accepts(
            original: "Ask neve to deploy the staging server and email the board before dinner tonight.",
            candidate: "Ask Niamh to deploy tonight.",
            style: .clean,
            glossaryTerms: glossary
        )
        #expect(!dropElsewhereWithRepair.accepted)
        #expect(dropElsewhereWithRepair.reason == "clause_dropped")

        // 5. Adversarial clause drop right next to a repaired glossary name MUST still be rejected (capped credit).
        let dropAdjacentToRepair = DictationCleanupGuard.accepts(
            original: "Ping a luwa soon adayami about the quarterly budget review and send the final slides before Friday.",
            candidate: "Ping Oluwaseun Adeyemi.",
            style: .clean,
            glossaryTerms: glossary
        )
        #expect(!dropAdjacentToRepair.accepted)
        #expect(dropAdjacentToRepair.reason == "clause_dropped")

        // 6. Overwriting an already-exact glossary term with a different glossary name (seen on Apple FM:
        //    "Quabina Mensah" -> "Oluwaseun Adeyemi") MUST be rejected, while fixing only the misheard
        //    first name ("Quabina Mensah" -> "Kwabena Mensah") passes.
        let wrongGlossarySwap = DictationCleanupGuard.accepts(
            original: "Quabina Mensah joined the platform team today.",
            candidate: "Oluwaseun Adeyemi joined the platform team today.",
            style: .clean,
            glossaryTerms: glossary
        )
        #expect(!wrongGlossarySwap.accepted)
        #expect(wrongGlossarySwap.reason == "clause_dropped")

        let rightFirstNameRepair = DictationCleanupGuard.accepts(
            original: "Quabina Mensah joined the platform team today.",
            candidate: "Kwabena Mensah joined the platform team today.",
            style: .clean,
            glossaryTerms: glossary
        )
        #expect(rightFirstNameRepair.accepted)
    }

    @Test("DictationCleanupGuard credits only sound-alike name spans, never a short clause dropped beside the repaired name")
    func cleanupGuardGlossaryCreditIsPhonetic() {
        let glossary = ["PostgreSQL", "Oluwaseun Adeyemi", "Niamh", "Kwabena", "Mensah"]

        // The counterexample: 2 inserted name tokens used to buy 4 credits, so "cancel" was credited and
        // "cancel the meeting tomorrow" vanished at 5/7 = 71% retention. Only "luwa soon adayami" sounds like
        // the name, so retention is 4/7 and the drop is caught.
        let shortClauseDrop = DictationCleanupGuard.accepts(
            original: "Send it to a luwa soon adayami and cancel the meeting tomorrow.",
            candidate: "Send it to Oluwaseun Adeyemi.",
            style: .clean,
            glossaryTerms: glossary
        )
        #expect(!shortClauseDrop.accepted)
        #expect(shortClauseDrop.reason == "clause_dropped")

        // A genuine phonetic repair that needs the credit (4/6 = 67% without it) is still accepted.
        let original = "Tell Aluwasun Adayemi the deploy finished early."
        let repaired = "Tell Oluwaseun Adeyemi the deploy finished early."
        #expect(!DictationCleanupGuard.accepts(original: original, candidate: repaired, style: .clean).accepted)
        #expect(DictationCleanupGuard.accepts(original: original, candidate: repaired, style: .clean, glossaryTerms: glossary).accepted)
        #expect(SoundAlikeSpelling.spokenSpanMatches(["a", "luwa", "soon"], term: "Oluwaseun"))
        #expect(SoundAlikeSpelling.spokenSpanMatches(["aluwasun"], term: "Oluwaseun"))
        #expect(SoundAlikeSpelling.spokenSpanMatches(["adayami"], term: "Adeyemi"))
        #expect(!SoundAlikeSpelling.spokenSpanMatches(["cancel"], term: "Adeyemi"))
        #expect(!SoundAlikeSpelling.spokenSpanMatches(["quabina"], term: "Oluwaseun"))
        #expect(!SoundAlikeSpelling.spokenSpanMatches(["meeting", "tomorrow"], term: "Oluwaseun"))

        // A wrong-person swap earns nothing, even where the new name has no exact token in the original.
        let wrongPerson = DictationCleanupGuard.accepts(
            original: "Tell Quabina Asante the deploy finished early.",
            candidate: "Tell Oluwaseun Adeyemi the deploy finished early.",
            style: .clean,
            glossaryTerms: glossary
        )
        #expect(!wrongPerson.accepted)
        let wrongGlossarySwap = DictationCleanupGuard.accepts(
            original: "Quabina Mensah joined the platform team today.",
            candidate: "Oluwaseun Adeyemi joined the platform team today.",
            style: .clean,
            glossaryTerms: glossary
        )
        #expect(!wrongGlossarySwap.accepted)

        // Ordinary-word dictionary entries ("Fast Local") never earn credit for rewritten text.
        let commonWordEntry = DictationCleanupGuard.accepts(
            original: "Switch to the quick device cleanup tonight please.",
            candidate: "Switch to Fast Local.",
            style: .clean,
            glossaryTerms: ["Fast Local"],
            isCommonWord: { ["fast", "local", "quick", "device", "cleanup", "tonight", "please", "switch"].contains($0) }
        )
        #expect(!commonWordEntry.accepted)
        #expect(commonWordEntry.reason == "clause_dropped")
    }

    @Test("DictationCleanupGuard rejects silent negation drops and additions unless the speaker self-corrected")
    func cleanupGuardProtectsNegationPolarity() {
        #expect(DictationCleanupGuard.accepts(
            original: "Don't merge and don't deploy.", candidate: "Merge and don't deploy.", style: .clean
        ).reason == "negation_dropped")
        #expect(DictationCleanupGuard.accepts(
            original: "There is a bug.", candidate: "There is no bug.", style: .clean
        ).reason == "negation_added")
        #expect(DictationCleanupGuard.accepts(
            original: "There is no bug.", candidate: "There is a bug.", style: .clean
        ).reason == "negation_dropped")
        #expect(DictationCleanupGuard.accepts(
            original: "No rush.", candidate: "Rush.", style: .clean
        ).reason == "negation_dropped")
        #expect(DictationCleanupGuard.accepts(
            original: "None of them worked.", candidate: "All of them worked.", style: .clean
        ).reason == "negation_dropped")
        #expect(DictationCleanupGuard.accepts(
            original: "No that's fine", candidate: "No, that's fine.", style: .clean
        ).accepted)
        #expect(DictationCleanupGuard.accepts(
            original: "No I don't think so", candidate: "No, I don't think so.", style: .clean
        ).accepted)
        #expect(DictationCleanupGuard.accepts(
            original: "No no no, that's fine.", candidate: "No, that's fine.", style: .clean
        ).accepted)
        #expect(DictationCleanupGuard.accepts(
            original: "We don't, um, we don't deploy.", candidate: "We don't deploy.", style: .clean
        ).accepted)

        let dropped = DictationCleanupGuard.accepts(
            original: "I will not be able to make the meeting tomorrow.",
            candidate: "I will be able to make the meeting tomorrow.",
            style: .polished
        )
        #expect(!dropped.accepted)
        #expect(dropped.reason == "negation_dropped")

        let droppedContraction = DictationCleanupGuard.accepts(
            original: "I didn't approve that change.",
            candidate: "I approved that change.",
            style: .clean
        )
        #expect(!droppedContraction.accepted)
        #expect(droppedContraction.reason == "negation_dropped")

        let droppedSecond = DictationCleanupGuard.accepts(
            original: "Do not call Alice and do not call Bob.",
            candidate: "Do not call Alice and do call Bob.",
            style: .clean
        )
        #expect(!droppedSecond.accepted)
        #expect(droppedSecond.reason == "negation_dropped")

        let added = DictationCleanupGuard.accepts(
            original: "We will join the call at three.",
            candidate: "We won't join the call at three.",
            style: .clean
        )
        #expect(!added.accepted)
        #expect(added.reason == "negation_added")

        // Legitimate contraction rewrites, equivalent negations, and self-corrections stay accepted.
        #expect(DictationCleanupGuard.accepts(
            original: "I do not want to go today.",
            candidate: "I don't want to go today.",
            style: .polished
        ).accepted)
        #expect(DictationCleanupGuard.accepts(
            original: "I dont think that works.",
            candidate: "I don't think that works.",
            style: .clean
        ).accepted)
        #expect(DictationCleanupGuard.accepts(
            original: "I did not have any time.",
            candidate: "I had no time.",
            style: .polished
        ).accepted)
        #expect(DictationCleanupGuard.accepts(
            original: "I won't go, actually I will go.",
            candidate: "I will go.",
            style: .clean
        ).accepted)
    }

    @Test("CloudTextClient normalizes Google/OpenAI quota exhaustion to 402 while keeping transient RPM bursts as 429")
    func cloudQuotaNormalization() throws {
        let googleQuota = #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"You exceeded your current quota, please check your plan and billing details."}}"#
        let googleBurst = #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"You exceeded your current quota, please check your plan and billing details. Quota exceeded for metric: GenerateRequestsPerMinute, limit: 15"}}"#
        let googleZeroLimit = #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"You exceeded your current quota. Metric: GenerateRequestsPerMinute, limit: 0"}}"#
        let openaiQuota = #"{"error":{"code":"insufficient_quota","message":"You exceeded your current quota"}}"#

        #expect(CloudTextClient.normalizedHTTPStatus(status: 429, body: googleQuota, provider: .google) == 402)
        #expect(CloudTextClient.normalizedHTTPStatus(status: 429, body: googleBurst, provider: .google) == 429)
        #expect(CloudTextClient.normalizedHTTPStatus(status: 429, body: googleZeroLimit, provider: .google) == 402)
        #expect(CloudTextClient.normalizedHTTPStatus(status: 429, body: openaiQuota, provider: .openai) == 402)
        #expect(CloudTextClient.normalizedHTTPStatus(status: 429, body: #"{"error":{"type":"rate_limit_error"}}"#, provider: .anthropic) == 429)
    }

    @Test("CloudFailoverCleanupStage backs off Google for 7 days on out-of-tokens and switches Automatic to the next keyed provider, while manual preserves Invariant 5")
    func cloudCleanupSevenDayBackoffAndSonnetFailover() async throws {
        let suite = "afterword.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CloudCleanupFailureStore(defaults: defaults)

        let googleQuotaBody = #"{"error":{"code":429,"status":"RESOURCE_EXHAUSTED","message":"You exceeded your current quota, please check your plan and billing details."}}"#
        let googleOKBody = #"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Ship it with Gemini."}]}}]}"#
        let sonnetOKBody = #"{"stop_reason":"end_turn","content":[{"type":"text","text":"Ship it with Sonnet."}]}"#

        let state = Mutex<(googleStatus: Int, calls: [String])>((429, []))
        let client = CloudTextClient { request in
            let host = request.url?.host ?? ""
            let isGoogle = host.contains("googleapis.com")
            let status = state.withLock { s -> Int in
                s.calls.append(isGoogle ? "google" : "anthropic")
                return isGoogle ? s.googleStatus : 200
            }
            let body = isGoogle ? (status == 200 ? googleOKBody : googleQuotaBody) : sonnetOKBody
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }

        let day0 = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = Mutex(day0)
        let seenModels = Mutex<[CloudTextModel]>([])

        let stage = CloudFailoverCleanupStage(
            config: DictationCloudCleanupConfig(model: .gemini35FlashLite),
            isAutomatic: true,
            extraDeniedBundleIDs: nil,
            apiKeys: { $0 == .openai ? [] : [CloudAPIKey("key", for: $0)] },
            failures: store,
            client: client,
            now: { clock.withLock { $0 } },
            onModelOutcome: { model, outcome in
                if case .success = outcome { seenModels.withLock { $0.append(model) } }
            }
        )
        let request = DictationCleanupRequest(text: "ship it", style: .clean, appBundleID: nil, vocabulary: DictationVocabulary())

        // Day 0: Google returns out-of-quota 429 -> normalized 402 -> backed off 7 days -> fails over immediately to Sonnet.
        let first = try await stage.cleanup(request)
        #expect(first == "Ship it with Sonnet.")
        let googleKey = CloudAPIKey("key", for: .google)
        #expect(store.isBackedOff(googleKey, now: day0))
        #expect(!store.isBackedOff(CloudAPIKey("key", for: .anthropic), now: day0))
        #expect(state.withLock { $0.calls } == ["google", "anthropic"])
        #expect(seenModels.withLock { $0 } == [.sonnet55])
        #expect(CloudCleanupFailover.prewarmModel(
            primary: .gemini35FlashLite, isAutomatic: true, failures: store,
            apiKeys: { $0 == .openai ? [] : [CloudAPIKey("key", for: $0)] }, now: day0
        ) == .sonnet55)

        // Day 3: Google is skipped completely (0 calls to Google), Sonnet answers directly.
        clock.withLock { $0 = day0.addingTimeInterval(3 * 86_400) }
        let second = try await stage.cleanup(request)
        #expect(second == "Ship it with Sonnet.")
        #expect(state.withLock { $0.calls } == ["google", "anthropic", "anthropic"])

        // Manual mode during backoff: Invariant 5 — never calls Google or substitutes Sonnet, throws .backedOff(.google).
        let manual = CloudFailoverCleanupStage(
            config: DictationCloudCleanupConfig(model: .gemini35FlashLite),
            isAutomatic: false,
            extraDeniedBundleIDs: nil,
            apiKeys: { [CloudAPIKey("key", for: $0)] },
            failures: store,
            client: client,
            now: { clock.withLock { $0 } }
        )
        await #expect(throws: CloudTextError.backedOff(.google)) {
            _ = try await manual.cleanup(request)
        }
        #expect(state.withLock { $0.calls.count } == 3)

        // Day 7 + 1 s: backoff expires, Google is tried again and clears its failure once healthy.
        state.withLock { $0.googleStatus = 200 }
        clock.withLock { $0 = day0.addingTimeInterval(7 * 86_400 + 1) }
        let third = try await stage.cleanup(request)
        #expect(third == "Ship it with Gemini.")
        #expect(!store.isBackedOff(googleKey, now: day0))
        #expect(state.withLock { $0.calls } == ["google", "anthropic", "anthropic", "google"])

        // No key for the selected provider: Automatic goes on to one that has a key.
        let noGoogleKey = CloudFailoverCleanupStage(
            config: DictationCloudCleanupConfig(model: .gemini35FlashLite),
            isAutomatic: true,
            extraDeniedBundleIDs: nil,
            apiKeys: { $0 == .anthropic ? [CloudAPIKey("key", for: $0)] : [] },
            failures: store,
            client: client,
            now: { clock.withLock { $0 } }
        )
        #expect(try await noGoogleKey.cleanup(request) == "Ship it with Sonnet.")
        #expect(state.withLock { $0.calls.count } == 5)
        #expect(CloudCleanupFailover.prewarmModel(
            primary: .gemini35FlashLite, isAutomatic: true, failures: store,
            apiKeys: { $0 == .anthropic ? [CloudAPIKey("key", for: $0)] : [] }, now: clock.withLock { $0 }
        ) == .sonnet55)
    }
}
