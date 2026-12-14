import Foundation

/// Why a cloud translation reply was refused before its text was read.
public enum CloudTranslationError: Error, Equatable, Sendable {
    /// The reply stopped at its token limit (`max_tokens`, `MAX_TOKENS`, `incomplete`): a cut-off
    /// translation never goes into the field. Cleanup accepts these; translation doesn't.
    case truncated(String)
    case missingAPIKey
}

/// Text-only BYOK translation over the same three APIs as cloud cleanup, with the same headers
/// (`AnthropicCleanupClient`, `GeminiCleanupClient`, `OpenAICleanupClient`), its own request
/// bodies (`TranslationCloudModel`'s settings, the translation prompt) and a stricter reading of
/// the reply: a truncated one is refused (`CloudTranslationError.truncated`), then the cleanup
/// clients' parsers check refusals, stop reasons and empty text.
public struct CloudTranslationClient: Sendable {
    public typealias DataLoader = AnthropicCleanupClient.DataLoader

    private let loader: DataLoader

    public init(loader: @escaping DataLoader = { request in
        try await URLSession.shared.data(for: request)
    }) {
        self.loader = loader
    }

    /// Room for the reply: Chinese is about a token a character, with a floor for OpenAI's
    /// reasoning tokens, which count against the same limit.
    static func maxOutputTokens(for prompt: TranslationPromptBuilder.Prompt) -> Int {
        max(1_024, min(4_096, prompt.user.count * 3))
    }

    public static func buildRequest(
        prompt: TranslationPromptBuilder.Prompt,
        model: TranslationCloudModel,
        apiKey: String,
        timeoutSeconds: TimeInterval
    ) throws -> URLRequest {
        let maxTokens = maxOutputTokens(for: prompt)
        switch model.provider {
        case .anthropic:
            var payload: [String: Any] = [
                "model": model.rawValue,
                "max_tokens": maxTokens,
                "fallbacks": "default",
                "system": [["type": "text", "text": prompt.system, "cache_control": ["type": "ephemeral"]]],
                "messages": [["role": "user", "content": prompt.user]],
            ]
            if let thinking = model.anthropicThinkingType {
                payload["thinking"] = ["type": thinking]
            }
            let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            return AnthropicCleanupClient.buildURLRequest(apiKey: apiKey, body: body, timeoutSeconds: timeoutSeconds)
        case .google:
            var genConfig: [String: Any] = ["temperature": 0.1, "maxOutputTokens": maxTokens]
            if let level = model.geminiThinkingLevel {
                genConfig["thinkingConfig"] = ["thinkingLevel": level]
            } else {
                genConfig["thinkingConfig"] = ["thinkingBudget": 0]
            }
            let payload: [String: Any] = [
                "systemInstruction": ["parts": [["text": prompt.system]]],
                "contents": [["role": "user", "parts": [["text": prompt.user]]]],
                "generationConfig": genConfig,
            ]
            let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model.rawValue):generateContent")!)
            request.httpMethod = "POST"
            request.timeoutInterval = timeoutSeconds
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            request.httpBody = body
            return request
        case .openai:
            var payload: [String: Any] = [
                "model": model.rawValue,
                "instructions": prompt.system,
                "input": prompt.user,
                "max_output_tokens": maxTokens,
            ]
            if let effort = model.openAIReasoningEffort {
                payload["reasoning"] = ["effort": effort]
            }
            let body = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            return OpenAICleanupClient.buildURLRequest(apiKey: apiKey, body: body, timeoutSeconds: timeoutSeconds)
        }
    }

    /// The reply's text, refusing a truncated reply before the provider's own checks.
    public static func parseResponse(data: Data, statusCode: Int, provider: DictationCloudProvider) throws -> String {
        if (200...299).contains(statusCode),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            switch provider {
            case .anthropic:
                if let stop = object["stop_reason"] as? String, stop == "max_tokens" {
                    throw CloudTranslationError.truncated(stop)
                }
            case .google:
                if let first = (object["candidates"] as? [[String: Any]])?.first,
                   let finish = first["finishReason"] as? String, finish == "MAX_TOKENS" {
                    throw CloudTranslationError.truncated(finish)
                }
            case .openai:
                if let status = object["status"] as? String, status == "incomplete" {
                    throw CloudTranslationError.truncated(status)
                }
            }
        }
        switch provider {
        case .anthropic: return try AnthropicCleanupClient.parseResponse(data: data, statusCode: statusCode)
        case .google: return try GeminiCleanupClient.parseResponse(data: data, statusCode: statusCode)
        case .openai: return try OpenAICleanupClient.parseResponse(data: data, statusCode: statusCode)
        }
    }

    public func translate(
        prompt: TranslationPromptBuilder.Prompt,
        model: TranslationCloudModel,
        apiKey: String,
        timeoutSeconds: TimeInterval
    ) async throws -> String {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw CloudTranslationError.missingAPIKey }
        let request = try Self.buildRequest(prompt: prompt, model: model, apiKey: key, timeoutSeconds: timeoutSeconds)
        let (data, response) = try await loader(request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        return try Self.parseResponse(data: data, statusCode: status, provider: model.provider)
    }
}

/// Which engine a translation came from.
public enum TranslationEngine: Equatable, Sendable {
    case cloud(TranslationCloudModel)
    /// Apple Foundation Models on the iPhone (DEC-19's fallback): the strip says "On-device".
    case onDevice

    public var isOnDevice: Bool { self == .onDevice }

    public var logName: String {
        switch self {
        case .cloud(let model): model.rawValue
        case .onDevice: "apple-fm"
        }
    }
}

/// How a translation ended.
public enum TranslationOutcome: Equatable, Sendable {
    case translated(String, engine: TranslationEngine, milliseconds: Int)
    /// Already Chinese: nothing was sent and nothing changes.
    case alreadyChinese
    /// No words to translate.
    case nothingToTranslate
    case tooLong
    /// Neither engine gave a usable translation; the English stays. `cloud` and `onDevice` say
    /// why each didn't (nil: not tried).
    case failed(cloud: String?, onDevice: String?)
}

/// One translation engine for `TranslationPipeline`: nil `run` means it can't be used now, with
/// `unavailableReason` saying why (no key, Apple Intelligence off, little memory).
public struct TranslationAttempt: Sendable {
    public typealias Run = @Sendable (TranslationPromptBuilder.Prompt) async throws -> String

    public let run: Run?
    public let unavailableReason: String?
    public let deadline: Duration

    public init(run: Run?, unavailableReason: String? = nil, deadline: Duration) {
        self.run = run
        self.unavailableReason = unavailableReason
        self.deadline = deadline
    }

    public static func unavailable(_ reason: String) -> TranslationAttempt {
        TranslationAttempt(run: nil, unavailableReason: reason, deadline: .zero)
    }
}

/// The 中 key's engine order (DEC-19): the chosen cloud model first; then, with the fallback on,
/// Apple Foundation Models on the iPhone; otherwise the English stays. Each reply is checked by
/// `TranslationValidator` before it counts, and each engine races its deadline.
public enum TranslationPipeline {
    /// A translation's waits, apart from dictation cleanup's, so cleanup's hide-abort doesn't
    /// cut one short (and `abortAll` ends only these).
    public static let registry = DictationCleanupDeadlineGate.Registry()

    /// Ends every translation still waiting (the keyboard is going away; nothing can go in now).
    public static func abortAll() {
        registry.abortActiveForHide()
    }

    public static func run(
        source: String,
        settings: KeyboardTranslationSettings,
        cloud: TranslationAttempt,
        onDevice: TranslationAttempt,
        registry: DictationCleanupDeadlineGate.Registry = TranslationPipeline.registry
    ) async -> TranslationOutcome {
        switch TranslationSource.classify(source) {
        case .alreadyChinese: return .alreadyChinese
        case .nothingToTranslate: return .nothingToTranslate
        case .tooLong: return .tooLong
        case .translatable: break
        }
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = TranslationPromptBuilder.build(text: text, settings: settings)

        var cloudReason: String?
        if let run = cloud.run {
            switch await attempt(run, prompt: prompt, source: text, deadline: cloud.deadline, registry: registry) {
            case .success(let (translated, ms)):
                return .translated(translated, engine: .cloud(settings.model), milliseconds: ms)
            case .failure(let reason):
                cloudReason = reason.text
            }
        } else {
            cloudReason = cloud.unavailableReason ?? "unavailable"
        }

        // The keyboard went away (`abortAll`): nothing can go in, so nothing more is tried.
        guard cloudReason != "hidden", settings.onDeviceFallback else { return .failed(cloud: cloudReason, onDevice: nil) }
        guard let run = onDevice.run else {
            return .failed(cloud: cloudReason, onDevice: onDevice.unavailableReason ?? "unavailable")
        }
        switch await attempt(run, prompt: prompt, source: text, deadline: onDevice.deadline, registry: registry) {
        case .success(let (translated, ms)):
            return .translated(translated, engine: .onDevice, milliseconds: ms)
        case .failure(let reason):
            return .failed(cloud: cloudReason, onDevice: reason.text)
        }
    }

    private struct Reason: Error { let text: String }

    private static func attempt(
        _ run: @escaping TranslationAttempt.Run,
        prompt: TranslationPromptBuilder.Prompt,
        source: String,
        deadline: Duration,
        registry: DictationCleanupDeadlineGate.Registry
    ) async -> Result<(String, Int), Reason> {
        let started = ContinuousClock.now
        let raced = await DictationCleanupDeadlineGate.race(deadline: deadline, registry: registry) {
            try await run(prompt)
        }
        let elapsed = started.duration(to: .now).components
        let ms = Int(elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
        switch raced {
        case .value(.success(let raw)):
            switch TranslationValidator.accept(raw, source: source) {
            case .success(let text): return .success((text, ms))
            case .failure(let rejection): return .failure(Reason(text: "rejected_\(rejection.rawValue)"))
            }
        case .value(.failure(let error)):
            return .failure(Reason(text: reason(for: error)))
        case .deadline:
            return .failure(Reason(text: "timeout"))
        case .hidden:
            return .failure(Reason(text: "hidden"))
        }
    }

    /// A short, text-free label for an error (diagnostics and the strip's notice).
    public static func reason(for error: any Error) -> String {
        if let error = error as? CloudTranslationError {
            switch error {
            case .truncated: return "truncated"
            case .missingAPIKey: return "missing_key"
            }
        }
        if let error = error as? AnthropicCleanupError {
            switch error {
            case .missingAPIKey: return "missing_key"
            case .httpError(let code, _): return "http_\(code)"
            case .refused: return "refused"
            case .unexpectedStopReason(let why): return "stop_\(why)"
            case .emptyOutput: return "empty"
            case .invalidResponse: return "invalid_response"
            case .deniedApp, .secureTarget: return "blocked"
            }
        }
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff: return "offline"
            case .timedOut: return "timeout"
            default: return "network_\(error.code.rawValue)"
            }
        }
        let ns = error as NSError
        return "\(ns.domain):\(ns.code)"
    }
}
