import Foundation

public enum CloudTextError: Error, LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case backedOff(DictationCloudProvider)
    case deniedApp
    case secureTarget
    case httpError(Int, String)
    case refused(String)
    /// The reply hit its token limit. Part of one is never used: it would drop the end of what was said or selected.
    case truncated(String)
    case unexpectedStopReason(String)
    case emptyOutput
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey: "No API key configured in Keychain for the selected cloud model."
        case .backedOff(let provider): "\(provider.displayName) cleanup is paused after an account/quota failure."
        case .deniedApp: "Cloud cleanup is disabled for this app."
        case .secureTarget: "Cloud cleanup is disabled in secure fields."
        case .httpError(let code, let body): "The cloud model returned HTTP \(code): \(body.prefix(160))"
        case .refused(let reason): "The cloud model refused (\(reason)); used on-device text."
        case .truncated(let reason): "The cloud model's reply was cut off (\(reason))."
        case .unexpectedStopReason(let reason): "Unexpected stop reason '\(reason)'."
        case .emptyOutput: "The cloud model returned empty text."
        case .invalidResponse: "Invalid JSON response from the cloud model."
        }
    }

    /// A short, text-free label for any error of a cloud or on-device model, for logs, training records and the
    /// keyboard's notices.
    public static func label(for error: any Error) -> String {
        switch error {
        case CloudTextError.missingAPIKey: return "missing_key"
        case CloudTextError.backedOff(let provider): return "backed_off_\(provider.rawValue)"
        case CloudTextError.deniedApp: return "denied_app"
        case CloudTextError.secureTarget: return "secure_target"
        case CloudTextError.httpError(let code, _): return "http_\(code)"
        case CloudTextError.refused(let why): return "refused_\(why)"
        case CloudTextError.truncated: return "truncated"
        case CloudTextError.unexpectedStopReason(let why): return "stop_\(why)"
        case CloudTextError.emptyOutput: return "empty"
        case CloudTextError.invalidResponse: return "invalid_response"
        case URLError.notConnectedToInternet, URLError.networkConnectionLost, URLError.dataNotAllowed,
             URLError.internationalRoamingOff: return "offline"
        case URLError.timedOut: return "timeout"
        case let error as URLError: return "network_\(error.code.rawValue)"
        case let why as AppleFoundationModels.Unavailable: return why.rawValue
        default: return "\((error as NSError).domain):\((error as NSError).code)"
        }
    }
}

/// Text-only requests to Google, Anthropic or OpenAI with the user's own key, for dictation cleanup and the
/// keyboard's translation. The key travels only in a header, never in a URL, and why a reply stopped is read before
/// its text, so a refusal never goes in as dictation.
public struct CloudTextClient: Sendable {
    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let loader: DataLoader

    public init(loader: @escaping DataLoader = { try await URLSession.shared.data(for: $0) }) {
        self.loader = loader
    }

    public func cleanup(
        prompt: DictationCleanupPromptBuilder.BuiltPrompt, apiKey: String, config: DictationCloudCleanupConfig
    ) async throws -> String {
        // Thinking counts as output on some models: at least 1,024, so it never uses up the limit before the text.
        // Multi-sentence Edit Mode rewrites get extra room so long selections don't truncate mid-rewrite.
        let maxTokens = prompt.isEditMode
            ? max(1_536, min(4_096, prompt.userPrompt.count * 2))
            : max(1_024, min(2_048, prompt.userPrompt.count * 2))
        return try await reply(
            system: prompt.systemPrompt, user: prompt.userPrompt, model: config.model, apiKey: apiKey,
            maxTokens: maxTokens,
            timeout: TimeInterval(config.effectiveTimeoutMs) / 1_000
        )
    }

    /// Chinese is about a token a character.
    public func translate(
        prompt: TranslationPromptBuilder.Prompt, model: CloudTextModel, apiKey: String, timeoutSeconds: TimeInterval
    ) async throws -> String {
        try await reply(
            system: prompt.system, user: prompt.user, model: model, apiKey: apiKey,
            maxTokens: max(1_024, min(4_096, prompt.user.count * 3)), timeout: timeoutSeconds
        )
    }

    /// A plain text reply, for recording summaries: the same requests, error handling and stop-reason checks.
    public func generate(
        system: String, user: String, model: CloudTextModel, apiKey: String, maxTokens: Int, timeout: TimeInterval
    ) async throws -> String {
        try await reply(system: system, user: user, model: model, apiKey: apiKey, maxTokens: maxTokens, timeout: timeout)
    }

    /// Opens the provider's connection while the user is still speaking, so the text doesn't wait for a TLS handshake
    /// (about 150 ms). It sends nothing of the dictation, and no key; the default loader uses the same session.
    public static func openConnection(for model: CloudTextModel) {
        guard let root = URL(string: "/", relativeTo: endpoint(for: model)) else { return }
        var request = URLRequest(url: root, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        request.httpMethod = "HEAD"
        URLSession.shared.dataTask(with: request).resume()
    }

    private func reply(
        system: String, user: String, model: CloudTextModel, apiKey: String,
        maxTokens: Int, timeout: TimeInterval
    ) async throws -> String {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CloudTextError.missingAPIKey }
        var request = URLRequest(url: Self.endpoint(for: model), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = Self.headers(for: model.provider, apiKey: key)
        request.httpBody = try JSONSerialization.data(
            withJSONObject: Self.body(system: system, user: user, model: model, maxTokens: maxTokens), options: [.sortedKeys]
        )
        let (data, response) = try await loader(request)
        return try Self.text(in: data, status: (response as? HTTPURLResponse)?.statusCode ?? 200, from: model.provider)
    }

    // MARK: The three APIs

    private static func endpoint(for model: CloudTextModel) -> URL {
        switch model.provider {
        case .google: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model.rawValue):generateContent")!
        case .anthropic: URL(string: "https://api.anthropic.com/v1/messages")!
        case .openai: URL(string: "https://api.openai.com/v1/responses")!
        }
    }

    private static func headers(for provider: DictationCloudProvider, apiKey: String) -> [String: String] {
        switch provider {
        case .google: ["content-type": "application/json", "x-goog-api-key": apiKey]
        case .anthropic: [
            "content-type": "application/json", "x-api-key": apiKey,
            "anthropic-version": "2023-06-01", "anthropic-beta": "server-side-fallback-2026-07-01",
        ]
        case .openai: ["content-type": "application/json", "Authorization": "Bearer \(apiKey)"]
        }
    }

    private static func body(system: String, user: String, model: CloudTextModel, maxTokens: Int) -> [String: Any] {
        switch model.provider {
        case .google:
            return [
                "systemInstruction": ["parts": [["text": system]]],
                "contents": [["role": "user", "parts": [["text": user]]]],
                "generationConfig": ["temperature": 0.1, "maxOutputTokens": maxTokens].merging(model.thinking) { $1 },
            ]
        case .anthropic:
            return [
                "model": model.rawValue,
                "max_tokens": maxTokens,
                "fallbacks": "default",
                "system": [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]],
                "messages": [["role": "user", "content": user]],
            ].merging(model.thinking) { $1 }
        case .openai:
            return [
                "model": model.rawValue,
                "instructions": system,
                "input": user,
                "max_output_tokens": maxTokens,
                "store": false, // OpenAI keeps the text otherwise
            ].merging(model.thinking) { $1 }
        }
    }

    static func text(in data: Data, status: Int, from provider: DictationCloudProvider) throws -> String {
        guard (200...299).contains(status) else {
            let message = String(data: data, encoding: .utf8) ?? ""
            let normalized = normalizedHTTPStatus(status: status, body: message, provider: provider)
            throw CloudTextError.httpError(normalized, message)
        }
        guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CloudTextError.invalidResponse }

        let stop: String
        let parts: [[String: Any]]
        switch provider {
        case .google:
            if let reason = (reply["promptFeedback"] as? [String: Any])?["blockReason"] as? String, !reason.isEmpty {
                throw CloudTextError.refused(reason)
            }
            guard let candidate = (reply["candidates"] as? [[String: Any]])?.first else { throw CloudTextError.invalidResponse }
            stop = candidate["finishReason"] as? String ?? "STOP"
            let content = candidate["content"] as? [String: Any]
            parts = (content?["parts"] as? [[String: Any]] ?? []).filter { $0["thought"] as? Bool != true }
        case .anthropic:
            stop = reply["stop_reason"] as? String ?? ""
            parts = (reply["content"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "text" }
        case .openai:
            let blocks = (reply["output"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "message" }
                .flatMap { $0["content"] as? [[String: Any]] ?? [] }
            let refuses = blocks.contains { $0["type"] as? String == "refusal" }
            stop = refuses ? "refusal" : reply["status"] as? String ?? "completed"
            parts = blocks.filter { $0["type"] as? String == "output_text" }
        }

        switch stop {
        case "STOP", "end_turn", "completed": break
        case "MAX_TOKENS", "max_tokens", "incomplete": throw CloudTextError.truncated(stop)
        case "refusal", "SAFETY", "RECITATION", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII": throw CloudTextError.refused(stop)
        default: throw CloudTextError.unexpectedStopReason(stop)
        }
        let text = parts.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw CloudTextError.emptyOutput }
        return text
    }

    /// Maps provider-specific invalid-key and out-of-tokens/quota/billing responses onto HTTP 401 and 402 so
    /// account/quota exhaustion triggers the 7-day backoff while transient per-minute bursts stay 429.
    static func normalizedHTTPStatus(status: Int, body: String, provider: DictationCloudProvider) -> Int {
        let lower = body.lowercased()
        if provider == .google, status == 400, body.contains("API_KEY_INVALID") {
            return 401
        }
        if provider == .anthropic, status == 400 || status == 429,
           lower.contains("credit balance is too low")
            || lower.contains("api usage limits")
            || lower.contains("spend limit")
            || lower.contains("usage limit") {
            return 402
        }
        if provider == .google, status == 400 || status == 403 || status == 429 {
            let isTransientBurst = lower.contains("per minute")
                || lower.contains("perminute")
                || lower.contains("requestsperminute")
                || lower.contains("tokensperminute")
                || lower.contains("rate limit")
            let isZeroOrHardLimit = lower.contains("limit: 0")
                || lower.contains("billing_disabled")
                || lower.contains("billing account")
                || lower.contains("generaterequestsperday")
                || lower.contains("requestsperday")
                || lower.contains("tokensperday")
                || lower.contains("out of api tokens")
            if isTransientBurst && !isZeroOrHardLimit {
                return status
            }
            let isQuotaOrBilling = isZeroOrHardLimit
                || lower.contains("exceeded your current quota")
                || lower.contains("plan and billing")
                || lower.contains("free_tier")
                || lower.contains("insufficient quota")
                || lower.contains("quota")
            if isQuotaOrBilling {
                return 402
            }
        }
        if provider == .openai, status == 403 || status == 429,
           lower.contains("insufficient_quota")
            || lower.contains("exceeded your current quota")
            || lower.contains("billing") {
            return 402
        }
        return status
    }
}

/// The curated cloud models. Cleanup defaults to Gemini 3.5 Flash-Lite: the fastest, with the best errors for its speed
/// over 205 synthetic pairs and 540 real iPhone transcripts (docs/DECISIONS.md §11). Translation defaults to Claude
/// Sonnet 5.5, which read most like a native texter over 30 casual texts (docs/DECISIONS.md §20). Of the others Haiku is
/// the fastest, Sol matched Sonnet's tone about 0.4 s slower, Flash-Lite once changed a name and Terra is the most literal.
public enum CloudTextModel: String, Codable, Sendable, Identifiable {
    case gemini35FlashLite = "gemini-3.5-flash-lite"
    case sonnet55 = "claude-sonnet-5-5"
    case haiku55 = "claude-haiku-5-5"
    case gemini4Hydrogen = "gemini-4-hydrogen"
    case gpt61Terra = "gpt-6.1-terra"
    case opus55 = "claude-opus-5-5"
    case gpt62Sol = "gpt-6.2-sol"

    /// In menu order.
    public static let forCleanup: [CloudTextModel] = [.gemini35FlashLite, .sonnet55, .haiku55, .gemini4Hydrogen, .gpt62Sol, .gpt61Terra, .opus55]
    public static let forTranslation: [CloudTextModel] = [.sonnet55, .haiku55, .gpt62Sol, .gemini35FlashLite, .gpt61Terra]

    /// A saved choice, if it is one of `models`.
    public init?(saved rawValue: String?, among models: [CloudTextModel]) {
        guard let model = rawValue.flatMap(CloudTextModel.init(rawValue:)), models.contains(model) else { return nil }
        self = model
    }

    public var id: String { rawValue }

    public var provider: DictationCloudProvider {
        switch self {
        case .gemini35FlashLite, .gemini4Hydrogen: .google
        case .sonnet55, .haiku55, .opus55: .anthropic
        case .gpt61Terra, .gpt62Sol: .openai
        }
    }

    /// Its name in the cleanup menus.
    public var displayName: String {
        switch self {
        case .gemini35FlashLite: "Gemini 3.5 Flash-Lite (Fastest · Recommended)"
        case .sonnet55: "Claude Sonnet 5.5 (Highest Accuracy)"
        case .haiku55: "Claude Haiku 5.5 (Fast)"
        case .gemini4Hydrogen: "Gemini 4 Hydrogen (Most Conservative)"
        case .gpt61Terra: "GPT-6.1 Terra (Fast)"
        case .opus55: "Claude Opus 5.5 (Low Effort)"
        case .gpt62Sol: "GPT-6.2 Sol"
        }
    }

    /// Its name alone ("Gemini 3.5 Flash-Lite").
    public var shortName: String { displayName.components(separatedBy: " (")[0] }

    public var translationName: String {
        switch self {
        case .sonnet55: "Claude Sonnet 5.5 (Most natural · Recommended)"
        case .haiku55: "Claude Haiku 5.5 (Fastest)"
        case .gpt62Sol: "GPT-6.2 Sol (Natural · Slower)"
        case .gemini35FlashLite: "Gemini 3.5 Flash-Lite (Slangy)"
        case .gpt61Terra: "GPT-6.1 Terra (Literal · Slowest)"
        case .gemini4Hydrogen, .opus55: displayName
        }
    }

    /// How much each model thinks, in its provider's own fields: the least it accepts (Sol rejects "none"), or for
    /// Claude the setting measured fastest and most accurate. Sol also names the service tier it was measured on.
    var thinking: [String: Any] {
        switch self {
        case .gemini35FlashLite: ["thinkingConfig": ["thinkingLevel": "MINIMAL"]]
        case .gemini4Hydrogen: ["thinkingConfig": ["thinkingLevel": "LOW"]]
        case .sonnet55: ["thinking": ["type": "between_tools"]]
        case .haiku55: ["thinking": ["type": "disabled"]]
        case .opus55: ["output_config": ["effort": "low"]]
        case .gpt61Terra: ["reasoning": ["effort": "none"]]
        case .gpt62Sol: ["reasoning": ["effort": "low"], "service_tier": "default"]
        }
    }
}
