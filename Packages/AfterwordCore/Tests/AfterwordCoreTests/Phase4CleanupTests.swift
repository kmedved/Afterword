import Foundation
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

    @Test("AnthropicCleanupClient builds Opus 5.5 low-effort prompt-cached request with server-side fallback")
    func anthropicRequestBuilding() throws {
        let req = DictationCleanupRequest(
            text: "Let's meet Tuesday, actually Wednesday at 3.",
            style: .clean,
            appBundleID: "com.apple.mail",
            vocabulary: DictationVocabulary(terms: ["Afterword", "CloudKit"])
        )
        let built = DictationCleanupPromptBuilder.build(request: req, includeSurroundingContext: false)
        #expect(!built.isEditMode)
        #expect(built.systemPrompt.contains("Afterword"))
        #expect(!built.userPrompt.contains("surrounding_context"))

        let body = try AnthropicCleanupClient.buildRequestBody(prompt: built, model: .opus55)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == "claude-opus-5-5")
        #expect(json["fallbacks"] as? String == "default")
        let outputConfig = try #require(json["output_config"] as? [String: Any])
        #expect(outputConfig["effort"] as? String == "low")
        let systemBlocks = try #require(json["system"] as? [[String: Any]])
        let cacheControl = try #require(systemBlocks.first?["cache_control"] as? [String: Any])
        #expect(cacheControl["type"] as? String == "ephemeral")

        let urlReq = AnthropicCleanupClient.buildURLRequest(apiKey: "sk-ant-test", body: body, timeoutSeconds: 2.5)
        #expect(urlReq.value(forHTTPHeaderField: "anthropic-beta") == AnthropicCleanupClient.fallbackBetaHeader)
        #expect(urlReq.value(forHTTPHeaderField: "x-api-key") == "sk-ant-test")
    }

    @Test("AnthropicCleanupClient checks stop_reason before reading text and rejects refusals")
    func anthropicResponseParsing() throws {
        let okJSON = """
        {"stop_reason":"end_turn","content":[{"type":"text","text":"Let's meet Wednesday at 3."}]}
        """.data(using: .utf8)!
        #expect(try AnthropicCleanupClient.parseResponse(data: okJSON, statusCode: 200) == "Let's meet Wednesday at 3.")

        let refusalJSON = """
        {"stop_reason":"refusal","content":[{"type":"text","text":"I cannot assist with that."}]}
        """.data(using: .utf8)!
        #expect(throws: AnthropicCleanupError.refused("refusal")) {
            _ = try AnthropicCleanupClient.parseResponse(data: refusalJSON, statusCode: 200)
        }

        #expect(throws: AnthropicCleanupError.httpError(503, "overloaded")) {
            _ = try AnthropicCleanupClient.parseResponse(data: Data("overloaded".utf8), statusCode: 503)
        }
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

    @Test("Cloud refusal or offline error cleanly falls back to on-device formatted text")
    func offlineAndRefusalFallback() async {
        struct RefusingStage: DictationCleanupStage {
            var displayName: String { "Claude" }
            func cleanup(_ request: DictationCleanupRequest) async throws -> String {
                throw AnthropicCleanupError.refused("refusal")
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

        // Unknown cleanupTier in persisted JSON falls back safely to .rulesOnly without losing other keys.
        let badJSON = #"{"cleanupTier":"future_tier","editModeEnabled":false}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(MacDictationPreferences.self, from: badJSON)
        #expect(decoded.cleanupTier == .rulesOnly)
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

    @Test("Automatic cleanup tier routes chat/mail/prose to Foundation Models and code/terminal to Rules Only")
    func automaticPerAppCleanupRouting() throws {
        var prefs = MacDictationPreferences()
        prefs.cleanupTier = .automatic
        prefs.perAppProfiles = true

        // Chat, Mail, and general prose get on-device Apple Foundation Models.
        #expect(prefs.resolvedCleanupTier(forBundleID: "net.whatsapp.WhatsApp") == .foundationModels)
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.MobileSMS") == .foundationModels)
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.tinyspeck.slackmacgap") == .foundationModels)
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.mail") == .foundationModels)
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.TextEdit") == .foundationModels)

        // Code/prompt boxes and terminals stay on fast Rules Only.
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.t3tools.t3code") == .rulesOnly)
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.anthropic.claudefordesktop") == .rulesOnly)
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.dt.Xcode") == .rulesOnly)
        #expect(prefs.resolvedCleanupTier(forBundleID: "com.apple.Terminal") == .rulesOnly)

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

    @Test("DictationCleanupSkipPolicy skips URL/search/secure/verbatim and clean 1-2 word replies only")
    func cleanupSkipPolicy() {
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "Sounds good.", style: .casual))
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "Yes!", style: .clean))
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "open weather app", style: .clean, isSearchOrURLField: true))
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "hello world test", style: .verbatim))
        #expect(DictationCleanupSkipPolicy.shouldSkipLLM(text: "secret token value", style: .clean, isSecure: true))

        // Should NOT skip real prose, homophones, stutters, fillers, or Edit Mode.
        #expect(!DictationCleanupSkipPolicy.shouldSkipLLM(text: "The plane in Spain", style: .clean))
        #expect(!DictationCleanupSkipPolicy.shouldSkipLLM(text: "Um yes", style: .casual))
        #expect(!DictationCleanupSkipPolicy.shouldSkipLLM(text: "the the", style: .casual))
        #expect(!DictationCleanupSkipPolicy.shouldSkipLLM(text: "shorter", style: .clean, hasSelectionForEdit: true))
    }

    @Test("Casual prompt enforces human texting tone and ASR homophone repair")
    func casualAndHomophonePromptRules() {
        let req = DictationCleanupRequest(
            text: "um like can we meet at the coffee shop",
            style: .casual,
            appBundleID: "net.whatsapp.WhatsApp",
            vocabulary: DictationVocabulary(terms: ["Afterword"])
        )
        let built = DictationCleanupPromptBuilder.build(request: req)
        #expect(built.systemPrompt.contains("em-dashes"))
        #expect(built.systemPrompt.contains("homophones"))
        #expect(built.systemPrompt.contains("never substitute"))
    }
}
