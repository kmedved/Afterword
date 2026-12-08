import Foundation

/// Which cleanup tier runs between the deterministic formatter and insertion.
///
/// Always defaults to `.rulesOnly` (zero latency overhead). On-device tiers never touch the network.
/// `.anthropicCloud` is strictly opt-in, sends **text only** (audio NEVER leaves the device), honors
/// the password-manager deny-list, and falls back gracefully to the on-device formatter on timeout,
/// network error, or refusal.
public enum DictationCleanupTier: String, Codable, CaseIterable, Sendable, Identifiable {
    case rulesOnly
    case foundationModels
    case localLLM
    case anthropicCloud

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .rulesOnly: "Rules Only (Fastest · On-Device)"
        case .foundationModels: "Apple Foundation Models (On-Device)"
        case .localLLM: "Local LLM Endpoint (Loopback)"
        case .anthropicCloud: "Claude Cloud Cleanup (Text-Only BYOK)"
        }
    }

    public var shortBadge: String {
        switch self {
        case .rulesOnly: "Rules"
        case .foundationModels: "On-Device AI"
        case .localLLM: "Local LLM"
        case .anthropicCloud: "Cloud"
        }
    }

    public var usesCloud: Bool {
        self == .anthropicCloud
    }
}

/// Curated Anthropic Claude models for opt-in text-only dictation cleanup.
public enum DictationCloudModel: String, Codable, CaseIterable, Sendable, Identifiable {
    case opus55 = "claude-opus-5-5"
    case sonnet55 = "claude-sonnet-5-5"
    case haiku55 = "claude-haiku-5-5"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .opus55: "Claude Opus 5.5 (Low Effort · Recommended)"
        case .sonnet55: "Claude Sonnet 5.5"
        case .haiku55: "Claude Haiku 5.5 (Fastest)"
        }
    }

    /// Adaptive reasoning effort passed in `output_config.effort` for Opus 5.5.
    public var effortLevel: String? {
        switch self {
        case .opus55: return "low"
        case .sonnet55, .haiku55: return nil
        }
    }
}

/// A reusable user-defined dictation mode (name + prompt + cleanup tier + style options).
public struct DictationCustomMode: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var systemPrompt: String
    public var cleanupTier: DictationCleanupTier?
    public var baseStyle: DictationStyle
    public var endsWithPeriod: Bool?
    public var codeSymbols: Bool?
    public var preserveLowercaseTerms: Bool?

    public init(
        id: UUID = UUID(),
        name: String,
        systemPrompt: String,
        cleanupTier: DictationCleanupTier? = nil,
        baseStyle: DictationStyle = .clean,
        endsWithPeriod: Bool? = nil,
        codeSymbols: Bool? = nil,
        preserveLowercaseTerms: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.systemPrompt = systemPrompt
        self.cleanupTier = cleanupTier
        self.baseStyle = baseStyle
        self.endsWithPeriod = endsWithPeriod
        self.codeSymbols = codeSymbols
        self.preserveLowercaseTerms = preserveLowercaseTerms
    }

    public static let starterModes: [DictationCustomMode] = [
        DictationCustomMode(
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555501")!,
            name: "Tight Prose",
            systemPrompt: "Fix grammar, remove filler words and false starts, and resolve mid-sentence self-corrections cleanly while preserving the speaker's exact meaning and voice.",
            baseStyle: .clean
        ),
        DictationCustomMode(
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555502")!,
            name: "Concise Email",
            systemPrompt: "Format as crisp, natural email prose with clean paragraph breaks and professional punctuation. Do not invent greetings or sign-offs unless spoken.",
            baseStyle: .polished
        ),
        DictationCustomMode(
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555503")!,
            name: "Code & Prompt",
            systemPrompt: "Preserve all technical identifiers, CLI flags, filenames, and code symbols verbatim. Tighten surrounding English instructions without altering technical tokens.",
            baseStyle: .clean,
            endsWithPeriod: false,
            codeSymbols: true,
            preserveLowercaseTerms: true
        ),
    ]
}

/// Configuration for on-device local LLM and opt-in text-only Anthropic cloud cleanup.
/// API keys are NEVER stored here — they live exclusively in macOS Keychain.
public struct DictationCloudCleanupConfig: Codable, Equatable, Sendable {
    public var model: DictationCloudModel
    /// Timeout ceiling in milliseconds (clamped 500...10_000).
    public var timeoutMs: Int
    /// Strictly opt-in: off by default so surrounding text around the cursor never leaves the Mac.
    public var sendSurroundingContext: Bool
    /// Optional iCloud Keychain sync for the BYOK API key (`kSecAttrSynchronizable`). Off by default.
    public var syncKeyInICloudKeychain: Bool
    /// Local OpenAI-compatible endpoint (e.g. MLX Server, Ollama, LM Studio). Loopback-only by default.
    public var localLLMEndpoint: String
    public var localLLMModel: String
    /// Must remain `false` unless the user explicitly permits a non-loopback LAN endpoint.
    public var allowNonLoopbackLocalLLM: Bool

    public init(
        model: DictationCloudModel = .opus55,
        timeoutMs: Int = 2_500,
        sendSurroundingContext: Bool = false,
        syncKeyInICloudKeychain: Bool = false,
        localLLMEndpoint: String = "http://127.0.0.1:11434/v1/chat/completions",
        localLLMModel: String = "mlx-community/Qwen2.5-3B-Instruct-4bit",
        allowNonLoopbackLocalLLM: Bool = false
    ) {
        self.model = model
        self.timeoutMs = timeoutMs
        self.sendSurroundingContext = sendSurroundingContext
        self.syncKeyInICloudKeychain = syncKeyInICloudKeychain
        self.localLLMEndpoint = localLLMEndpoint
        self.localLLMModel = localLLMModel
        self.allowNonLoopbackLocalLLM = allowNonLoopbackLocalLLM
    }

    public var effectiveTimeoutMs: Int {
        min(max(timeoutMs, 500), 10_000)
    }

    /// Returns true if `endpointURL` points to localhost / loopback (`127.0.0.1`, `::1`, `localhost`).
    public static func isLoopbackURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    private enum CodingKeys: String, CodingKey {
        case model
        case timeoutMs
        case sendSurroundingContext
        case syncKeyInICloudKeychain
        case localLLMEndpoint
        case localLLMModel
        case allowNonLoopbackLocalLLM
    }

    public init(from decoder: Decoder) throws {
        let defaults = DictationCloudCleanupConfig()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawModel = (try? c.decodeIfPresent(String.self, forKey: .model)) ?? nil
        self.model = rawModel.flatMap(DictationCloudModel.init(rawValue:)) ?? defaults.model
        self.timeoutMs = ((try? c.decodeIfPresent(Int.self, forKey: .timeoutMs)) ?? nil) ?? defaults.timeoutMs
        self.sendSurroundingContext = ((try? c.decodeIfPresent(Bool.self, forKey: .sendSurroundingContext)) ?? nil) ?? defaults.sendSurroundingContext
        self.syncKeyInICloudKeychain = ((try? c.decodeIfPresent(Bool.self, forKey: .syncKeyInICloudKeychain)) ?? nil) ?? defaults.syncKeyInICloudKeychain
        self.localLLMEndpoint = ((try? c.decodeIfPresent(String.self, forKey: .localLLMEndpoint)) ?? nil) ?? defaults.localLLMEndpoint
        self.localLLMModel = ((try? c.decodeIfPresent(String.self, forKey: .localLLMModel)) ?? nil) ?? defaults.localLLMModel
        self.allowNonLoopbackLocalLLM = ((try? c.decodeIfPresent(Bool.self, forKey: .allowNonLoopbackLocalLLM)) ?? nil) ?? defaults.allowNonLoopbackLocalLLM
    }
}

/// Hard-coded privacy deny-list for cloud cleanup and Edit Mode context reads (password managers
/// and security apps). Cloud cleanup NEVER sends text captured while any denied app is frontmost.
public enum DictationPrivacyDenyList {
    public static let defaultDeniedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.dashlane.Dashlane",
        "com.lastpass.LastPass",
        "in.sinew.Enpass-Desktop",
    ]

    /// Returns `true` for known password managers, user-denied apps, or missing/unknown bundle IDs
    /// (fail-closed: cloud cleanup must never send text when the frontmost app cannot be identified).
    public static func isDenied(bundleID: String?, extraDenied: [String] = []) -> Bool {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        let lower = raw.lowercased()
        if defaultDeniedBundleIDs.contains(where: { $0.lowercased() == lower }) {
            return true
        }
        return extraDenied.contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower }
    }
}

/// Builds cache-friendly cleanup and Select-to-Rewrite prompts.
///
/// The system prompt is deterministic and stable across dictations (rules + optional mode + personal
/// dictionary) so Anthropic ephemeral prompt caching hits on subsequent utterances.
public enum DictationCleanupPromptBuilder {
    public struct BuiltPrompt: Sendable, Equatable {
        public let systemPrompt: String
        public let userPrompt: String
        public let isEditMode: Bool

        public init(systemPrompt: String, userPrompt: String, isEditMode: Bool) {
            self.systemPrompt = systemPrompt
            self.userPrompt = userPrompt
            self.isEditMode = isEditMode
        }
    }

    public static func build(
        request: DictationCleanupRequest,
        includeSurroundingContext: Bool = false
    ) -> BuiltPrompt {
        let terms = request.vocabulary.cleanedTerms
        let glossaryBlock: String
        if terms.isEmpty {
            glossaryBlock = ""
        } else {
            glossaryBlock = "\nPreferred spellings (preserve exact casing): " + terms.prefix(80).joined(separator: ", ") + "."
        }

        if let selected = request.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !selected.isEmpty,
           !request.isSecureTarget {
            var system = """
            You are a precise text editor rewriting selected text according to a user's spoken instruction.
            Apply the instruction faithfully and return ONLY the rewritten replacement text with no preamble, no quotes, no markdown fences, and no commentary.
            """
            if let modePrompt = request.customMode?.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
               !modePrompt.isEmpty {
                system += "\nAdditional style guidance: \(modePrompt)"
            }
            system += glossaryBlock
            let user = """
            <selected_text>
            \(selected)
            </selected_text>
            <spoken_instruction>
            \(request.text)
            </spoken_instruction>
            """
            return BuiltPrompt(systemPrompt: system, userPrompt: user, isEditMode: true)
        }

        let styleRule: String
        switch request.style {
        case .verbatim:
            styleRule = "Keep the speaker's exact words; only fix obvious punctuation or spelling errors."
        case .casual:
            styleRule = "Keep a relaxed, conversational tone suitable for chat; resolve self-corrections (e.g. 'Tuesday, actually Wednesday' -> 'Wednesday') and remove filler words."
        case .clean:
            styleRule = "Clean up filler words, stutters, and mid-sentence self-corrections (e.g. 'send it Tuesday, actually make that Wednesday' -> 'Send it Wednesday') while keeping the speaker's wording and meaning intact."
        case .polished:
            styleRule = "Produce crisp, well-punctuated prose, resolving self-corrections and false starts without inventing facts or changing meaning."
        case .notes:
            styleRule = "Format as clear, concise bullet points or structured notes, resolving self-corrections without inventing items."
        }

        var system = """
        You are an invisible dictation cleanup pass.
        \(styleRule)
        Preserve code identifiers, CLI flags, paths, numbers, and technical terms verbatim.
        Return ONLY the cleaned text — never add preamble, explanations, quotes, or markdown fences.
        """
        if let modePrompt = request.customMode?.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
           !modePrompt.isEmpty {
            system += "\nMode instructions: \(modePrompt)"
        }
        system += glossaryBlock

        var user = "<transcript>\n\(request.text)\n</transcript>"
        if includeSurroundingContext, !request.isSecureTarget {
            let before = request.textBefore?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let after = request.textAfter?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !before.isEmpty || !after.isEmpty {
                user = """
                <surrounding_context>
                before: \(before.suffix(120))
                after: \(after.prefix(120))
                </surrounding_context>
                \(user)
                """
            }
        }
        return BuiltPrompt(systemPrompt: system, userPrompt: user, isEditMode: false)
    }
}

// MARK: - Native Anthropic Messages API Client (Text-Only Opt-In)

public enum AnthropicCleanupError: Error, LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case deniedApp
    case secureTarget
    case httpError(Int, String)
    case refused(String)
    case unexpectedStopReason(String)
    case emptyOutput
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey: "No Anthropic API key configured in Keychain."
        case .deniedApp: "Cloud cleanup is disabled for this app."
        case .secureTarget: "Cloud cleanup is disabled in secure fields."
        case .httpError(let code, let body): "Anthropic API returned HTTP \(code): \(body.prefix(160))"
        case .refused(let reason): "Cloud cleanup refused (\(reason)); used on-device text."
        case .unexpectedStopReason(let reason): "Unexpected stop_reason '\(reason)'."
        case .emptyOutput: "Cloud cleanup returned empty text."
        case .invalidResponse: "Invalid JSON response from Anthropic API."
        }
    }
}

/// Lightweight native HTTPS client for `https://api.anthropic.com/v1/messages` using prompt caching,
/// `fallbacks: "default"`, `output_config.effort = "low"` for `claude-opus-5-5`, and strict
/// `stop_reason` validation before accepting text.
public struct AnthropicCleanupClient: Sendable {
    public static let endpointURL = URL(string: "https://api.anthropic.com/v1/messages")!
    public static let apiVersion = "2023-06-01"
    public static let fallbackBetaHeader = "server-side-fallback-2026-07-01"

    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let loader: DataLoader

    public init(loader: @escaping DataLoader = { request in
        try await URLSession.shared.data(for: request)
    }) {
        self.loader = loader
    }

    public static func buildRequestBody(
        prompt: DictationCleanupPromptBuilder.BuiltPrompt,
        model: DictationCloudModel
    ) throws -> Data {
        let inputChars = prompt.userPrompt.count
        let maxTokens = max(256, min(2_048, inputChars * 2))
        var payload: [String: Any] = [
            "model": model.rawValue,
            "max_tokens": maxTokens,
            "fallbacks": "default",
            "system": [
                [
                    "type": "text",
                    "text": prompt.systemPrompt,
                    "cache_control": ["type": "ephemeral"],
                ]
            ],
            "messages": [
                [
                    "role": "user",
                    "content": prompt.userPrompt,
                ]
            ],
        ]
        if let effort = model.effortLevel {
            payload["output_config"] = ["effort": effort]
        }
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    public static func buildURLRequest(
        apiKey: String,
        body: Data,
        timeoutSeconds: TimeInterval
    ) -> URLRequest {
        var req = URLRequest(url: endpointURL)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSeconds
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue(apiVersion, forHTTPHeaderField: "anthropic-version")
        req.setValue(fallbackBetaHeader, forHTTPHeaderField: "anthropic-beta")
        req.httpBody = body
        return req
    }

    public static func parseResponse(data: Data, statusCode: Int) throws -> String {
        guard (200...299).contains(statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw AnthropicCleanupError.httpError(statusCode, msg)
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AnthropicCleanupError.invalidResponse
        }
        // Check stop_reason BEFORE reading text (never silently paste a refusal).
        let stopReason = (obj["stop_reason"] as? String) ?? ""
        if stopReason == "refusal" {
            throw AnthropicCleanupError.refused(stopReason)
        }
        guard stopReason == "end_turn" || stopReason == "max_tokens" else {
            throw AnthropicCleanupError.unexpectedStopReason(stopReason)
        }
        guard let content = obj["content"] as? [[String: Any]] else {
            throw AnthropicCleanupError.invalidResponse
        }
        let text = content
            .compactMap { block -> String? in
                guard (block["type"] as? String) == "text" else { return nil }
                return block["text"] as? String
            }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw AnthropicCleanupError.emptyOutput
        }
        return text
    }

    public func cleanup(
        prompt: DictationCleanupPromptBuilder.BuiltPrompt,
        apiKey: String,
        config: DictationCloudCleanupConfig
    ) async throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw AnthropicCleanupError.missingAPIKey }
        let body = try Self.buildRequestBody(prompt: prompt, model: config.model)
        let req = Self.buildURLRequest(
            apiKey: trimmedKey,
            body: body,
            timeoutSeconds: TimeInterval(config.effectiveTimeoutMs) / 1_000.0
        )
        let (data, response) = try await loader(req)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 200
        return try Self.parseResponse(data: data, statusCode: statusCode)
    }
}
