import AfterwordCore
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Production-identical Apple Foundation Models Cleanup Stage

struct BenchFoundationModelsStage: DictationCleanupStage, Sendable {
    var displayName: String { "On-Device AI" }

    static func availabilityDescription() -> (available: Bool, label: String) {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return (true, "Ready (On-Device)")
            case .unavailable(let reason):
                return (false, "Unavailable (\(reason))")
            }
        }
        #endif
        return (false, "Requires macOS 26+")
    }

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            throw BenchError.unavailable("Requires macOS 26+")
        }
        guard case .available = SystemLanguageModel.default.availability else {
            throw BenchError.unavailable(Self.availabilityDescription().label)
        }
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let session = LanguageModelSession(instructions: built.systemPrompt)
        let response = try await session.respond(to: built.userPrompt, options: GenerationOptions(temperature: 0.1))
        let cleaned = Self.stripWrappers(response.content)
        guard !cleaned.isEmpty else {
            throw BenchError.empty
        }
        return cleaned
        #else
        throw BenchError.unavailable("FoundationModels unavailable")
        #endif
    }

    static func stripWrappers(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), text.hasSuffix("```") {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count >= 3 {
                text = lines.dropFirst().dropLast().joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        for tag in ["<transcript>", "</transcript>", "<rewritten>", "</rewritten>"] {
            text = text.replacingOccurrences(of: tag, with: "")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum BenchError: Error, LocalizedError {
    case unavailable(String)
    case empty
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let s): s
        case .empty: "Empty response"
        case .http(let code, let body): "HTTP \(code): \(body.prefix(160))"
        }
    }
}

// MARK: - Production-identical Anthropic, Gemini, and Local MLX Cleanup Stages

struct BenchAnthropicStage: DictationCleanupStage, Sendable {
    let model: DictationCloudModel
    let apiKey: String
    let timeoutMs: Int
    let disableThinking: Bool
    let client = AnthropicCleanupClient()

    init(model: DictationCloudModel, apiKey: String, timeoutMs: Int, disableThinking: Bool = false) {
        self.model = model
        self.apiKey = apiKey
        self.timeoutMs = timeoutMs
        self.disableThinking = disableThinking
    }

    var displayName: String { disableThinking ? "\(model.rawValue) (no-think)" : model.rawValue }

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        if !disableThinking {
            let config = DictationCloudCleanupConfig(model: model, timeoutMs: timeoutMs)
            let raw = try await client.cleanup(prompt: built, apiKey: apiKey, config: config)
            let cleaned = BenchFoundationModelsStage.stripWrappers(raw)
            guard !cleaned.isEmpty else { throw BenchError.empty }
            return cleaned
        }
        let url = URL(string: "https://api.anthropic.com/v1/messages")!
        let payload: [String: Any] = [
            "model": model.rawValue,
            "max_tokens": 1024,
            "thinking": ["type": "disabled"],
            "system": built.systemPrompt,
            "messages": [["role": "user", "content": built.userPrompt]],
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = TimeInterval(timeoutMs) / 1_000.0
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw BenchError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blocks = json["content"] as? [[String: Any]] else {
            throw BenchError.empty
        }
        let text = blocks
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
        let cleaned = BenchFoundationModelsStage.stripWrappers(text)
        guard !cleaned.isEmpty else { throw BenchError.empty }
        return cleaned
    }
}

struct BenchGeminiStage: DictationCleanupStage, Sendable {
    let model: String
    let apiKey: String
    let timeoutMs: Int
    let thinkingLevel: String?

    init(model: String, apiKey: String, timeoutMs: Int, thinkingLevel: String? = nil) {
        self.model = model
        self.apiKey = apiKey
        self.timeoutMs = timeoutMs
        self.thinkingLevel = thinkingLevel
    }

    var displayName: String {
        if let thinkingLevel {
            return "\(model) (\(thinkingLevel.lowercased()))"
        }
        return model
    }

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let urlStr = "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(apiKey)"
        guard let url = URL(string: urlStr) else { throw BenchError.unavailable("Invalid Gemini URL") }
        let thinkingConfig: [String: Any] = if let thinkingLevel {
            ["thinkingLevel": thinkingLevel]
        } else {
            ["thinkingBudget": 0]
        }
        let payload: [String: Any] = [
            "systemInstruction": ["parts": [["text": built.systemPrompt]]],
            "contents": [["role": "user", "parts": [["text": built.userPrompt]]]],
            "generationConfig": [
                "temperature": 0.1,
                "maxOutputTokens": 1024,
                "thinkingConfig": thinkingConfig,
            ],
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = TimeInterval(timeoutMs) / 1_000.0
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw BenchError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            throw BenchError.empty
        }
        let text = parts
            .filter { ($0["thought"] as? Bool) != true }
            .compactMap { $0["text"] as? String }
            .joined()
        let cleaned = BenchFoundationModelsStage.stripWrappers(text)
        guard !cleaned.isEmpty else { throw BenchError.empty }
        return cleaned
    }
}

struct BenchOpenAIResponsesStage: DictationCleanupStage, Sendable {
    let model: String
    let effort: String
    let apiKey: String
    let timeoutMs: Int

    var displayName: String { "\(model) (\(effort))" }

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let url = URL(string: "https://api.openai.com/v1/responses")!
        let payload: [String: Any] = [
            "model": model,
            "instructions": built.systemPrompt,
            "input": built.userPrompt,
            "reasoning": ["effort": effort],
            "max_output_tokens": 1024,
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = TimeInterval(timeoutMs) / 1_000.0
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw BenchError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outputs = json["output"] as? [[String: Any]] else {
            throw BenchError.empty
        }
        var chunks: [String] = []
        for item in outputs where (item["type"] as? String) == "message" {
            if let contents = item["content"] as? [[String: Any]] {
                for c in contents where (c["type"] as? String) == "output_text" {
                    if let t = c["text"] as? String { chunks.append(t) }
                }
            }
        }
        let cleaned = BenchFoundationModelsStage.stripWrappers(chunks.joined())
        guard !cleaned.isEmpty else { throw BenchError.empty }
        return cleaned
    }
}

struct BenchCodexStage: DictationCleanupStage, Sendable {
    let model: String
    let effort: String
    let timeoutMs: Int

    var displayName: String { "\(model) (codex-\(effort))" }

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let prompt = built.systemPrompt + "\n\n" + built.userPrompt
        let model = self.model
        let effort = self.effort
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                proc.currentDirectoryURL = URL(fileURLWithPath: "/tmp")
                proc.arguments = [
                    "codex", "exec", "--json",
                    "-m", model,
                    "-c", "model_reasoning_effort=\(effort)",
                    "-c", "mcp_servers={}",
                    "-s", "read-only",
                    "--skip-git-repo-check",
                    "--ephemeral",
                    prompt,
                ]
                proc.standardInput = FileHandle.nullDevice
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                do {
                    try proc.run()
                } catch {
                    cont.resume(throwing: error)
                    return
                }
                let killer = DispatchWorkItem {
                    if proc.isRunning { proc.terminate() }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(timeoutMs), execute: killer)
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                killer.cancel()
                guard proc.terminationStatus == 0 else {
                    let msg = String(data: errData, encoding: .utf8) ?? "exit \(proc.terminationStatus)"
                    cont.resume(throwing: BenchError.http(Int(proc.terminationStatus), msg))
                    return
                }
                let stdout = String(data: outData, encoding: .utf8) ?? ""
                var lastText = ""
                for line in stdout.split(separator: "\n") {
                    guard let d = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                          (obj["type"] as? String) == "item.completed",
                          let item = obj["item"] as? [String: Any],
                          (item["type"] as? String) == "agent_message",
                          let text = item["text"] as? String else {
                        continue
                    }
                    lastText = text
                }
                let cleaned = BenchFoundationModelsStage.stripWrappers(lastText)
                if cleaned.isEmpty {
                    cont.resume(throwing: BenchError.empty)
                } else {
                    cont.resume(returning: cleaned)
                }
            }
        }
    }
}

struct BenchLocalLLMStage: DictationCleanupStage, Sendable {
    let endpointURL: URL
    let model: String
    let timeoutMs: Int

    var displayName: String { model }

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let payload: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "max_tokens": 1024,
            "messages": [
                ["role": "system", "content": built.systemPrompt],
                ["role": "user", "content": built.userPrompt],
            ],
        ]
        var req = URLRequest(url: endpointURL)
        req.httpMethod = "POST"
        req.timeoutInterval = TimeInterval(timeoutMs) / 1_000.0
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw BenchError.http(status, String(data: data, encoding: .utf8) ?? "")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let text = message["content"] as? String else {
            throw BenchError.empty
        }
        let cleaned = BenchFoundationModelsStage.stripWrappers(text)
        guard !cleaned.isEmpty else { throw BenchError.empty }
        return cleaned
    }
}


// MARK: - Hex CleanupTaggerV3.1 (bench-only port, `HexCleanupV3` target)

/// ASR policy for Hex's tagger: `qwen3` (punctuated: Cohere, Whisper), `parakeet`, `apple`, or
/// `auto` (real-ASR eval maps each engine to its family). `--tagger-asr` sets it.
nonisolated(unsafe) var benchTaggerASR = "qwen3"

func taggerASR(forEngine engine: String) -> String {
    guard benchTaggerASR == "auto" else { return benchTaggerASR }
    if engine.hasPrefix("parakeet") || engine == "fluid-speech-pro" { return "parakeet" }
    if engine.hasPrefix("apple") { return "apple" }
    return "qwen3"
}

/// The shipping `CleanupTagger` (AfterwordCore), installed through `CleanupTaggerModel.install`
/// (the pinned release, SHA-256 checked) into `AFTERWORD_CLEANUP_TAGGER_ROOT`, by default
/// `~/Library/Caches/afterword-hex-cleanup-tagger/root`.
let benchTaggerRoot: URL = {
    if let root = ProcessInfo.processInfo.environment["AFTERWORD_CLEANUP_TAGGER_ROOT"] {
        return URL(fileURLWithPath: root, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/afterword-hex-cleanup-tagger/root", isDirectory: true)
}()
let benchHexTagger = CleanupTagger(modelRoot: benchTaggerRoot, unloadsUnderMemoryPressure: false)

func taggerPolicy(_ asr: String) -> CleanupTagger.Policy {
    switch asr {
    case "parakeet": .parakeet
    case "apple": .apple
    default: .punctuated
    }
}

/// Installs the model on first use (about 30 MB from GitHub) and loads it.
func ensureBenchTagger() async -> Bool {
    if !benchHexTagger.isInstalled {
        fputs("Installing CleanupTaggerV3.1 into \(benchTaggerRoot.path)…\n", stderr)
        do {
            try await CleanupTaggerModel.install(root: benchTaggerRoot)
        } catch {
            fputs("Install failed: \(error.localizedDescription)\n", stderr)
            return false
        }
    }
    return await benchHexTagger.warm()
}

/// Post-format: the tagger fills the cleanup-tier slot after Afterword's rules, under the same
/// `DictationCleanupGuard` and post-cleanup style enforcement as the LLM tiers.
struct BenchHexTaggerStage: DictationCleanupStage, Sendable {
    var displayName: String { "Hex tagger" }
    let asr: String
    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        guard let out = await benchHexTagger.clean(
            request.text,
            casual: request.style == .casual,
            protectedTerms: request.vocabulary.recognitionHints,
            policy: taggerPolicy(asr)
        ) else { throw BenchError.empty }
        return out
    }
}

/// Pre-format, Hex's own order: the tagger reads the transcript as the recognizer wrote it, then
/// Afterword's full rules-only pipeline runs on its output. Handled in `runOneCase`/`evalClip`.
struct BenchHexTaggerPreStage: DictationCleanupStage, Sendable {
    var displayName: String { "Hex tagger (pre)" }
    func cleanup(_ request: DictationCleanupRequest) async throws -> String { request.text }
}

/// Runs the tagger on raw text first; returns the text to feed the rules-only pipeline, the
/// tagger's latency, and whether it produced output (nil means it failed open).
func taggerPreClean(_ raw: String, asr: String, style: DictationStyle, protectedTerms: [String]) async -> (text: String, ms: Int, ok: Bool) {
    guard style != .verbatim else { return (raw, 0, true) }
    let clock = ContinuousClock()
    let start = clock.now
    let out = await benchHexTagger.clean(raw, casual: style == .casual, protectedTerms: protectedTerms, policy: taggerPolicy(asr))
    let d = start.duration(to: clock.now)
    let ms = Int(d.components.seconds * 1000) + Int(d.components.attoseconds / 1_000_000_000_000_000)
    return (out ?? raw, ms, out != nil)
}

func runTaggerSmoke() async {
    print("=== Hex CleanupTaggerV3.1 smoke (Hex's real_v3_bundle cases) ===")
    print("Model loaded: \(await ensureBenchTagger())")
    let terms = ["useState", "CloudSync"]
    let cases = [
        "We can, uh, ship today.",
        "Keep useState and --no-verify unchanged.",
        "Let's meet at 1830.",
        "Send the report on Tuesday, no wait, Wednesday.",
        "Switch the Cloud sync client.",
        "Um, so I was going to send the notes at two thirty, actually let's meet tomorrow.",
        "I I think we should, uh, ship the the build on Friday, I mean Monday.",
        "email me at john dot smith at gmail dot com",
        "um so the meeting is at three pm no wait four pm",
    ]
    for asr in ["qwen3", "parakeet", "apple"] {
        for casual in [false, true] {
            for text in cases {
                let out = await benchHexTagger.clean(text, casual: casual, protectedTerms: terms, policy: taggerPolicy(asr), budget: 2.0) ?? "<nil>"
                print("\(asr) casual=\(casual): \(text.debugDescription) -> \(out.debugDescription)")
            }
        }
    }
}

func resolveBenchStage(args: [String]) -> (name: String, stage: (any DictationCleanupStage)?, status: String, deadline: Duration) {
    var stageArg = "fm"
    if let i = args.firstIndex(of: "--stage"), args.indices.contains(i + 1) {
        stageArg = args[i + 1]
    }
    let env = ProcessInfo.processInfo.environment
    switch stageArg {
    case "fm":
        let avail = BenchFoundationModelsStage.availabilityDescription()
        return ("foundationModels", avail.available ? BenchFoundationModelsStage() : nil, avail.label, .milliseconds(3_500))
    case "haiku":
        guard let key = env["ANTHROPIC_API_KEY"], !key.isEmpty else {
            return ("claude-haiku-5-5", nil, "Missing ANTHROPIC_API_KEY", .milliseconds(6_000))
        }
        return ("claude-haiku-5-5", BenchAnthropicStage(model: .haiku55, apiKey: key, timeoutMs: 8_000), "Ready (Anthropic API)", .milliseconds(8_000))
    case "haiku-nothink":
        guard let key = env["ANTHROPIC_API_KEY"], !key.isEmpty else {
            return ("claude-haiku-5-5-nothink", nil, "Missing ANTHROPIC_API_KEY", .milliseconds(6_000))
        }
        return ("claude-haiku-5-5-nothink", BenchAnthropicStage(model: .haiku55, apiKey: key, timeoutMs: 8_000, disableThinking: true), "Ready (Anthropic API, thinking=disabled)", .milliseconds(8_000))
    case "sonnet":
        guard let key = env["ANTHROPIC_API_KEY"], !key.isEmpty else {
            return ("claude-sonnet-5-5", nil, "Missing ANTHROPIC_API_KEY", .milliseconds(8_000))
        }
        return ("claude-sonnet-5-5", BenchAnthropicStage(model: .sonnet55, apiKey: key, timeoutMs: 8_000), "Ready (Anthropic API)", .milliseconds(8_000))
    case "opus":
        guard let key = env["ANTHROPIC_API_KEY"], !key.isEmpty else {
            return ("claude-opus-5-5", nil, "Missing ANTHROPIC_API_KEY", .milliseconds(12_000))
        }
        return ("claude-opus-5-5", BenchAnthropicStage(model: .opus55, apiKey: key, timeoutMs: 12_000), "Ready (Anthropic API)", .milliseconds(12_000))
    case "gemini-lite":
        guard let key = env["GEMINI_API_KEY"], !key.isEmpty else {
            return ("gemini-3.1-flash-lite", nil, "Missing GEMINI_API_KEY", .milliseconds(8_000))
        }
        return ("gemini-3.1-flash-lite", BenchGeminiStage(model: "gemini-3.1-flash-lite", apiKey: key, timeoutMs: 8_000), "Ready (Gemini API)", .milliseconds(8_000))
    case "gemini-35-lite":
        guard let key = env["GEMINI_API_KEY"], !key.isEmpty else {
            return ("gemini-3.5-flash-lite", nil, "Missing GEMINI_API_KEY", .milliseconds(8_000))
        }
        return ("gemini-3.5-flash-lite", BenchGeminiStage(model: "gemini-3.5-flash-lite", apiKey: key, timeoutMs: 8_000, thinkingLevel: "MINIMAL"), "Ready (Gemini API, MINIMAL)", .milliseconds(8_000))
    case "gemini-flash":
        guard let key = env["GEMINI_API_KEY"], !key.isEmpty else {
            return ("gemini-3.5-flash", nil, "Missing GEMINI_API_KEY", .milliseconds(8_000))
        }
        return ("gemini-3.5-flash", BenchGeminiStage(model: "gemini-3.5-flash", apiKey: key, timeoutMs: 8_000), "Ready (Gemini API)", .milliseconds(8_000))
    case "gemini-36-flash":
        guard let key = env["GEMINI_API_KEY"], !key.isEmpty else {
            return ("gemini-3.6-flash", nil, "Missing GEMINI_API_KEY", .milliseconds(8_000))
        }
        return ("gemini-3.6-flash", BenchGeminiStage(model: "gemini-3.6-flash", apiKey: key, timeoutMs: 8_000), "Ready (Gemini API, tb=0)", .milliseconds(8_000))
    case "hydrogen":
        guard let key = env["GEMINI_API_KEY"], !key.isEmpty else {
            return ("gemini-4-hydrogen", nil, "Missing GEMINI_API_KEY", .milliseconds(12_000))
        }
        return ("gemini-4-hydrogen", BenchGeminiStage(model: "gemini-4-hydrogen", apiKey: key, timeoutMs: 12_000, thinkingLevel: "LOW"), "Ready (Gemini API, LOW)", .milliseconds(12_000))
    case "openai-terra":
        guard let key = env["OPENAI_API_KEY"], !key.isEmpty else {
            return ("gpt-6.1-terra", nil, "Missing OPENAI_API_KEY", .milliseconds(8_000))
        }
        return ("gpt-6.1-terra", BenchOpenAIResponsesStage(model: "gpt-6.1-terra", effort: "none", apiKey: key, timeoutMs: 8_000), "Ready (OpenAI Responses API)", .milliseconds(8_000))
    case "openai-luna":
        guard let key = env["OPENAI_API_KEY"], !key.isEmpty else {
            return ("gpt-6-luna", nil, "Missing OPENAI_API_KEY", .milliseconds(8_000))
        }
        return ("gpt-6-luna", BenchOpenAIResponsesStage(model: "gpt-6-luna", effort: "none", apiKey: key, timeoutMs: 8_000), "Ready (OpenAI Responses API)", .milliseconds(8_000))
    case "terra":
        return ("gpt-6.1-terra", BenchCodexStage(model: "gpt-6.1-terra", effort: "none", timeoutMs: 25_000), "Ready (Codex CLI, effort=none)", .milliseconds(25_000))
    case "luna":
        return ("gpt-6-luna", BenchCodexStage(model: "gpt-6-luna", effort: "none", timeoutMs: 25_000), "Ready (Codex CLI, effort=none)", .milliseconds(25_000))
    case "tagger":
        return ("hex-tagger-post", BenchHexTaggerStage(asr: benchTaggerASR), benchHexTagger.isInstalled ? "Ready (CleanupTaggerV3.1, post-format)" : "Model missing", .milliseconds(1_500))
    case "tagger-prod":
        // The shipping stage exactly: punctuated policy, 200 ms tagger budget, fail-open.
        return ("fast-local", CleanupTaggerStage(tagger: benchHexTagger), "Ready (CleanupTaggerStage)", CleanupTaggerStage.deadline)
    case "tagger-pre":
        return ("hex-tagger-pre", BenchHexTaggerPreStage(), benchHexTagger.isInstalled ? "Ready (CleanupTaggerV3.1, pre-format)" : "Model missing", .milliseconds(1_500))
    case "local-llm":
        var urlStr = "http://127.0.0.1:18080/v1/chat/completions"
        var model = "mlx-community/Qwen2.5-14B-Instruct-4bit"
        if let i = args.firstIndex(of: "--local-url"), args.indices.contains(i + 1) { urlStr = args[i + 1] }
        if let i = args.firstIndex(of: "--local-model"), args.indices.contains(i + 1) { model = args[i + 1] }
        guard let url = URL(string: urlStr) else {
            return (model, nil, "Invalid --local-url", .milliseconds(8_000))
        }
        return (model, BenchLocalLLMStage(endpointURL: url, model: model, timeoutMs: 10_000), "Ready (\(urlStr))", .milliseconds(10_000))
    default:
        return (stageArg, nil, "Unknown --stage \(stageArg)", .milliseconds(3_500))
    }
}

// MARK: - Benchmark Corpus Definition (200 synthetic pairs, zero private data)

enum Category: String, CaseIterable, Codable {
    case selfCorrection = "self_correction"
    case fillersStutters = "fillers_stutters"
    case listsStructure = "lists_structure"
    case namesAmounts = "names_amounts"
    case codeCLI = "code_cli"
    case controls = "controls"
    case homophones = "homophones"
    case whatsappChat = "whatsapp_chat"

    var label: String {
        switch self {
        case .selfCorrection: "Self-corrections"
        case .fillersStutters: "Fillers & stutters"
        case .listsStructure: "Spoken lists"
        case .namesAmounts: "Names & amounts"
        case .codeCLI: "Code & CLI"
        case .controls: "Controls (no-drift)"
        case .homophones: "ASR & homophones"
        case .whatsappChat: "WhatsApp texting"
        }
    }
}

struct BenchCase: Sendable {
    let id: String
    let category: Category
    let appBundleID: String
    let styleOverride: DictationStyle?
    let input: String
    let reference: String
    /// Tokens that MUST appear in output (case-sensitive when `caseSensitiveTokens == true`).
    let requiredTokens: [String]
    /// Substrings or whole words (prefix `w:` for whole-word case-insensitive match) that MUST NOT appear.
    let forbidden: [String]
    let caseSensitiveTokens: Bool
    /// For controls: maximum allowed word edit distance vs reference (0 = must remain verbatim).
    let maxControlEdits: Int?

    init(
        _ id: String,
        _ category: Category,
        bundle: String = "com.apple.TextEdit",
        style: DictationStyle? = nil,
        input: String,
        ref: String,
        req: [String],
        forbid: [String] = [],
        exactCase: Bool = false,
        maxEdits: Int? = nil
    ) {
        self.id = id
        self.category = category
        self.appBundleID = bundle
        self.styleOverride = style
        self.input = input
        self.reference = ref
        self.requiredTokens = req
        self.forbidden = forbid
        self.caseSensitiveTokens = exactCase
        self.maxControlEdits = maxEdits
    }
}

let benchVocabulary = DictationVocabulary(terms: [
    "Afterword", "AfterwordCore", "CloudKit", "PostgreSQL", "FastAPI", "FluidAudio",
    "Parakeet", "Cohere", "SwiftUI", "WhisperKit", "XcodeGen", "Kubernetes",
    "GraphQL", "TypeScript", "PyTorch", "SQLite", "macOS", "iOS", "watchOS",
    "Siobhan", "Okafor", "Niamh", "Lindqvist", "Kwabena", "Mensah", "Thandiwe",
    "Abernathy", "Haugland", "Mateus", "Okonjo", "Priyanka", "Venkataraman",
    "Bartholomew", "Kowalczyk", "Oluwaseun", "Adeyemi", "Darko",
    "git", "swift", "kubectl", "npm", "docker", "pip", "rsync", "brew", "xcodebuild"
])

let benchProjectSymbols: [String] = [
    "DictationPipeline", "CloudSyncEngine", "TranscriptSegmentView",
    "MacDictationController", "AfterwordCloudSync", "AudioCaptureService",
    "KeyboardLocalDictation", "SoundAlikeSpelling", "TranscriptionCoordinator"
]

let corpus: [BenchCase] = [
    // MARK: 1. Self-corrections (25)
    BenchCase("sc_01", .selfCorrection, bundle: "com.apple.mail",
              input: "Let's ship the update on Tuesday, actually make that Wednesday.",
              ref: "Let's ship the update on Wednesday.",
              req: ["Wednesday"], forbid: ["w:tuesday", "w:actually"]),
    BenchCase("sc_02", .selfCorrection, bundle: "com.apple.mail",
              input: "Send the draft to Alex, wait no, send it to Jordan instead.",
              ref: "Send the draft to Jordan instead.",
              req: ["Jordan"], forbid: ["w:alex", "wait no"]),
    BenchCase("sc_03", .selfCorrection,
              input: "The budget is four thousand, sorry five thousand dollars.",
              ref: "The budget is $5,000.",
              req: ["5"], forbid: ["w:four", "w:sorry"]),
    BenchCase("sc_04", .selfCorrection,
              input: "Push the build to staging, I mean production.",
              ref: "Push the build to production.",
              req: ["production"], forbid: ["w:staging", "i mean"]),
    BenchCase("sc_05", .selfCorrection,
              input: "Book the conference room for two o'clock, no wait, three o'clock.",
              ref: "Book the conference room for 3:00.",
              req: ["3"], forbid: ["w:two", "no wait"]),
    BenchCase("sc_06", .selfCorrection,
              input: "Bring the red folder, scratch that, bring the blue folder.",
              ref: "Bring the blue folder.",
              req: ["blue", "folder"], forbid: ["w:red", "scratch that"]),
    BenchCase("sc_07", .selfCorrection, bundle: "com.apple.mail",
              input: "We need six licenses, actually make it eight licenses.",
              ref: "We need eight licenses.",
              req: ["licenses"], forbid: ["w:six", "w:actually"]),
    BenchCase("sc_08", .selfCorrection,
              input: "Meet me at the north entrance, sorry the south entrance.",
              ref: "Meet me at the south entrance.",
              req: ["south", "entrance"], forbid: ["w:north", "w:sorry"]),
    BenchCase("sc_09", .selfCorrection,
              input: "Use Python for the parser, wait no, use Swift.",
              ref: "Use Swift for the parser.",
              req: ["Swift", "parser"], forbid: ["w:python", "wait no"]),
    BenchCase("sc_10", .selfCorrection,
              input: "The flight leaves from Chicago, I mean Denver.",
              ref: "The flight leaves from Denver.",
              req: ["Denver"], forbid: ["w:chicago", "i mean"]),
    BenchCase("sc_11", .selfCorrection,
              input: "Order twelve boxes, actually fifteen boxes of paper.",
              ref: "Order fifteen boxes of paper.",
              req: ["boxes", "paper"], forbid: ["w:twelve", "w:actually"]),
    BenchCase("sc_12", .selfCorrection, bundle: "com.apple.mail",
              input: "Please review chapter three, no make that chapter four.",
              ref: "Please review chapter four.",
              req: ["chapter"], forbid: ["w:three", "make that"]),
    BenchCase("sc_13", .selfCorrection,
              input: "Set the timeout to ten seconds, sorry thirty seconds.",
              ref: "Set the timeout to 30 seconds.",
              req: ["timeout", "seconds"], forbid: ["w:ten", "w:sorry"]),
    BenchCase("sc_14", .selfCorrection,
              input: "Assign the ticket to Maya, wait no, assign it to Liam.",
              ref: "Assign the ticket to Liam.",
              req: ["Liam", "ticket"], forbid: ["w:maya", "wait no"]),
    BenchCase("sc_15", .selfCorrection,
              input: "We should call the vendor on Monday, actually Thursday morning.",
              ref: "We should call the vendor on Thursday morning.",
              req: ["Thursday", "morning"], forbid: ["w:monday", "w:actually"]),
    BenchCase("sc_16", .selfCorrection,
              input: "Save the export as CSV, scratch that, save it as JSON.",
              ref: "Save the export as JSON.",
              req: ["JSON"], forbid: ["w:csv", "scratch that"]),
    BenchCase("sc_17", .selfCorrection,
              input: "The sprint ends on May tenth, I mean May twelfth.",
              ref: "The sprint ends on May 12th.",
              req: ["May"], forbid: ["w:tenth", "i mean"]),
    BenchCase("sc_18", .selfCorrection,
              input: "Reserve a table for four, actually six people.",
              ref: "Reserve a table for six people.",
              req: ["table", "people"], forbid: ["w:four", "w:actually"]),
    BenchCase("sc_19", .selfCorrection,
              input: "Test on Safari first, wait no, test on Chrome first.",
              ref: "Test on Chrome first.",
              req: ["Chrome"], forbid: ["w:safari", "wait no"]),
    BenchCase("sc_20", .selfCorrection, bundle: "com.apple.mail",
              input: "The invoice number is 402, sorry 408.",
              ref: "The invoice number is 408.",
              req: ["408"], forbid: ["402", "w:sorry"]),
    BenchCase("sc_21", .selfCorrection,
              input: "Keep the margin at twelve pixels, no wait, sixteen pixels.",
              ref: "Keep the margin at 16 pixels.",
              req: ["margin", "pixels"], forbid: ["w:twelve", "no wait"]),
    BenchCase("sc_22", .selfCorrection,
              input: "Move the call to 10 AM, actually 11 AM works better.",
              ref: "Move the call to 11 AM.",
              req: ["11"], forbid: ["w:10", "w:actually"]),
    BenchCase("sc_23", .selfCorrection,
              input: "We will fly out on Friday, scratch that, Saturday morning.",
              ref: "We will fly out on Saturday morning.",
              req: ["Saturday", "morning"], forbid: ["w:friday", "scratch that"]),
    BenchCase("sc_24", .selfCorrection,
              input: "Use the small icon, I mean the medium icon.",
              ref: "Use the medium icon.",
              req: ["medium", "icon"], forbid: ["w:small", "i mean"]),
    BenchCase("sc_25", .selfCorrection,
              input: "Tell Priya we raised two million, sorry three million.",
              ref: "Tell Priya we raised three million.",
              req: ["Priya", "million"], forbid: ["w:two", "w:sorry"]),

    // MARK: 2. Fillers, stutters & false starts (25)
    BenchCase("fs_01", .fillersStutters,
              input: "Um, so I think we should, uh, merge the pull request today.",
              ref: "I think we should merge the pull request today.",
              req: ["merge", "pull request", "today"], forbid: ["w:um", "w:uh"]),
    BenchCase("fs_02", .fillersStutters, bundle: "com.tinyspeck.slackmacgap",
              input: "Uh can you, like, check if the build is green?",
              ref: "Can you check if the build is green?",
              req: ["check", "build", "green"], forbid: ["w:uh"]),
    BenchCase("fs_03", .fillersStutters,
              input: "We we really need to, um, fix the memory leak before shipping.",
              ref: "We really need to fix the memory leak before shipping.",
              req: ["fix", "memory leak", "shipping"], forbid: ["w:um", "we we"]),
    BenchCase("fs_04", .fillersStutters,
              input: "So basically, uh, the queue stalled because the lock file was stale.",
              ref: "The queue stalled because the lock file was stale.",
              req: ["queue", "stalled", "lock file", "stale"], forbid: ["w:uh"]),
    BenchCase("fs_05", .fillersStutters,
              input: "I wanted to, I wanted to follow up on the design review.",
              ref: "I wanted to follow up on the design review.",
              req: ["follow up", "design review"], forbid: ["wanted to, i wanted to", "wanted to i wanted to"]),
    BenchCase("fs_06", .fillersStutters, bundle: "com.tinyspeck.slackmacgap",
              input: "Hey, um, are you free for a quick, uh, sync after lunch?",
              ref: "Hey, are you free for a quick sync after lunch?",
              req: ["free", "quick", "sync", "lunch"], forbid: ["w:um", "w:uh"]),
    BenchCase("fs_07", .fillersStutters,
              input: "The the benchmark finished in, um, thirty four seconds.",
              ref: "The benchmark finished in 34 seconds.",
              req: ["benchmark", "finished", "seconds"], forbid: ["w:um", "the the"]),
    BenchCase("fs_08", .fillersStutters,
              input: "Uh let's make sure the, er, release notes mention the new shortcut.",
              ref: "Let's make sure the release notes mention the new shortcut.",
              req: ["release notes", "shortcut"], forbid: ["w:uh", "w:er"]),
    BenchCase("fs_09", .fillersStutters,
              input: "You know, um, the latency dropped by half after caching the model.",
              ref: "The latency dropped by half after caching the model.",
              req: ["latency", "dropped", "caching", "model"], forbid: ["w:um"]),
    BenchCase("fs_10", .fillersStutters,
              input: "Please, uh, restart the worker and, um, watch the logs for errors.",
              ref: "Please restart the worker and watch the logs for errors.",
              req: ["restart", "worker", "logs", "errors"], forbid: ["w:uh", "w:um"]),
    BenchCase("fs_11", .fillersStutters,
              input: "We should, we should probably wait until the migration completes.",
              ref: "We should probably wait until the migration completes.",
              req: ["wait", "migration", "completes"], forbid: ["should, we should", "should we should"]),
    BenchCase("fs_12", .fillersStutters,
              input: "Um, thanks for sending over the, uh, updated spreadsheet.",
              ref: "Thanks for sending over the updated spreadsheet.",
              req: ["thanks", "updated", "spreadsheet"], forbid: ["w:um", "w:uh"]),
    BenchCase("fs_13", .fillersStutters,
              input: "It took, uh, like three tries to reproduce the crash on the phone.",
              ref: "It took three tries to reproduce the crash on the phone.",
              req: ["tries", "reproduce", "crash", "phone"], forbid: ["w:uh"]),
    BenchCase("fs_14", .fillersStutters,
              input: "Can we, um, schedule the demo for, uh, tomorrow afternoon?",
              ref: "Can we schedule the demo for tomorrow afternoon?",
              req: ["schedule", "demo", "tomorrow", "afternoon"], forbid: ["w:um", "w:uh"]),
    BenchCase("fs_15", .fillersStutters,
              input: "The tests, the tests all passed on the first run.",
              ref: "The tests all passed on the first run.",
              req: ["tests", "passed", "first"], forbid: ["tests, the tests", "tests the tests"]),
    BenchCase("fs_16", .fillersStutters,
              input: "Uh, remember to close the socket before, um, exiting the loop.",
              ref: "Remember to close the socket before exiting the loop.",
              req: ["close", "socket", "exiting", "loop"], forbid: ["w:uh", "w:um"]),
    BenchCase("fs_17", .fillersStutters,
              input: "I think that, uh, the new keyboard layout feels much faster.",
              ref: "I think that the new keyboard layout feels much faster.",
              req: ["keyboard", "layout", "faster"], forbid: ["w:uh"]),
    BenchCase("fs_18", .fillersStutters,
              input: "Um, we saw zero regressions across, uh, all forty prompts.",
              ref: "We saw zero regressions across all 40 prompts.",
              req: ["regressions", "prompts"], forbid: ["w:um", "w:uh"]),
    BenchCase("fs_19", .fillersStutters,
              input: "Just, um, ping me when the, uh, upload finishes.",
              ref: "Just ping me when the upload finishes.",
              req: ["ping", "upload", "finishes"], forbid: ["w:um", "w:uh"]),
    BenchCase("fs_20", .fillersStutters,
              input: "Let's, let's keep the default off until we have real numbers.",
              ref: "Let's keep the default off until we have real numbers.",
              req: ["default", "off", "numbers"], forbid: ["let's, let's", "let's let's"]),
    BenchCase("fs_21", .fillersStutters,
              input: "Uh, the battery lasted all day even with, um, background sync on.",
              ref: "The battery lasted all day even with background sync on.",
              req: ["battery", "lasted", "background sync"], forbid: ["w:uh", "w:um"]),
    BenchCase("fs_22", .fillersStutters,
              input: "Could you, um, double check the signing certificate before archiving?",
              ref: "Could you double check the signing certificate before archiving?",
              req: ["signing", "certificate", "archiving"], forbid: ["w:um"]),
    BenchCase("fs_23", .fillersStutters,
              input: "There is, uh, one small typo left in the, um, third paragraph.",
              ref: "There is one small typo left in the third paragraph.",
              req: ["typo", "third", "paragraph"], forbid: ["w:uh", "w:um"]),
    BenchCase("fs_24", .fillersStutters,
              input: "We need to, um, verify the backup restores cleanly on a fresh disk.",
              ref: "We need to verify the backup restores cleanly on a fresh disk.",
              req: ["verify", "backup", "restores", "fresh disk"], forbid: ["w:um"]),
    BenchCase("fs_25", .fillersStutters,
              input: "Uh, I will send the summary right after, um, the standup ends.",
              ref: "I will send the summary right after the standup ends.",
              req: ["summary", "standup", "ends"], forbid: ["w:uh", "w:um"]),

    // MARK: 3. Spoken lists & structured notes (25)
    BenchCase("ls_01", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Release checklist: first run the unit tests, second verify code signing, third upload the archive.",
              ref: "Release checklist:\n- Run the unit tests\n- Verify code signing\n- Upload the archive",
              req: ["unit tests", "code signing", "archive"]),
    BenchCase("ls_02", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Grocery list: milk, sourdough bread, olive oil, and fresh basil.",
              ref: "Grocery list:\n- Milk\n- Sourdough bread\n- Olive oil\n- Fresh basil",
              req: ["milk", "sourdough", "olive oil", "basil"]),
    BenchCase("ls_03", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Three action items: one update the readme, two add regression tests, three tag the release.",
              ref: "Three action items:\n1. Update the readme\n2. Add regression tests\n3. Tag the release",
              req: ["readme", "regression tests", "tag"]),
    BenchCase("ls_04", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Bugs to investigate: first slow cold start, second missing icon in dark mode, third clipboard restore delay.",
              ref: "Bugs to investigate:\n- Slow cold start\n- Missing icon in dark mode\n- Clipboard restore delay",
              req: ["cold start", "dark mode", "clipboard"]),
    BenchCase("ls_05", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Packing list: passport, charger, rain jacket, running shoes.",
              ref: "Packing list:\n- Passport\n- Charger\n- Rain jacket\n- Running shoes",
              req: ["passport", "charger", "rain jacket", "running shoes"]),
    BenchCase("ls_06", .listsStructure, bundle: "com.apple.Notes", style: .clean,
              input: "We need three metrics: latency, memory footprint, and word error rate.",
              ref: "We need three metrics: latency, memory footprint, and word error rate.",
              req: ["latency", "memory footprint", "word error rate"]),
    BenchCase("ls_07", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Agenda for Monday: number one review Q3 numbers, number two finalize hiring plan, number three demo the prototype.",
              ref: "Agenda for Monday:\n1. Review Q3 numbers\n2. Finalize hiring plan\n3. Demo the prototype",
              req: ["Q3", "hiring plan", "prototype"]),
    BenchCase("ls_08", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Devices to test: Mac Studio, MacBook Pro, iPhone Duo, and Apple Watch.",
              ref: "Devices to test:\n- Mac Studio\n- MacBook Pro\n- iPhone Duo\n- Apple Watch",
              req: ["Mac Studio", "MacBook Pro", "iPhone Duo", "Apple Watch"]),
    BenchCase("ls_09", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Steps to recover: first check the lock file, second read the receipt ledger, third delete the temporary audio.",
              ref: "Steps to recover:\n1. Check the lock file\n2. Read the receipt ledger\n3. Delete the temporary audio",
              req: ["lock file", "receipt ledger", "temporary audio"]),
    BenchCase("ls_10", .listsStructure, bundle: "com.apple.Notes", style: .clean,
              input: "First check the retry behavior, then run the keyboard tests, and finally push the branch.",
              ref: "First check the retry behavior, then run the keyboard tests, and finally push the branch.",
              req: ["retry", "keyboard tests", "push"]),
    BenchCase("ls_11", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Open questions: should we keep defaults off, how fast is reload after eviction, and does it fit under 100 megabytes.",
              ref: "Open questions:\n- Should we keep defaults off?\n- How fast is reload after eviction?\n- Does it fit under 100 MB?",
              req: ["defaults", "eviction", "100"]),
    BenchCase("ls_12", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Supported export formats: plain text, timestamped, SRT, WebVTT, Markdown, and JSON.",
              ref: "Supported export formats:\n- Plain text\n- Timestamped\n- SRT\n- WebVTT\n- Markdown\n- JSON",
              req: ["SRT", "WebVTT", "Markdown", "JSON"]),
    BenchCase("ls_13", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Follow-ups: email legal about the license, deploy production schema, and archive the old branch.",
              ref: "Follow-ups:\n- Email legal about the license\n- Deploy production schema\n- Archive the old branch",
              req: ["license", "production schema", "archive"]),
    BenchCase("ls_14", .listsStructure, bundle: "com.apple.Notes", style: .clean,
              input: "Pick up coffee beans, oat milk, and paper filters on the way home.",
              ref: "Pick up coffee beans, oat milk, and paper filters on the way home.",
              req: ["coffee beans", "oat milk", "paper filters"]),
    BenchCase("ls_15", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Priority order: one crash safety, two transcription accuracy, three low latency, four polish.",
              ref: "Priority order:\n1. Crash safety\n2. Transcription accuracy\n3. Low latency\n4. Polish",
              req: ["crash safety", "accuracy", "latency", "polish"]),
    BenchCase("ls_16", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Hardware checks: microphone gain, speaker routing, Bluetooth fallback, and thermal throttling.",
              ref: "Hardware checks:\n- Microphone gain\n- Speaker routing\n- Bluetooth fallback\n- Thermal throttling",
              req: ["microphone", "speaker", "Bluetooth", "thermal"]),
    BenchCase("ls_17", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Two options: either run cleanup locally on device or leave it rules only by default.",
              ref: "Two options:\n- Run cleanup locally on device\n- Leave it rules only by default",
              req: ["locally", "rules only", "default"]),
    BenchCase("ls_18", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Meeting notes: confirmed launch date, assigned QA owner, deferred Android support.",
              ref: "Meeting notes:\n- Confirmed launch date\n- Assigned QA owner\n- Deferred Android support",
              req: ["launch date", "QA", "Android"]),
    BenchCase("ls_19", .listsStructure, bundle: "com.apple.Notes", style: .clean,
              input: "Check three directories: sources, tests, and scripts.",
              ref: "Check three directories: sources, tests, and scripts.",
              req: ["sources", "tests", "scripts"]),
    BenchCase("ls_20", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Benchmarks to run: first idle latency, second CPU contention, third 40-prompt coding accuracy.",
              ref: "Benchmarks to run:\n1. Idle latency\n2. CPU contention\n3. 40-prompt coding accuracy",
              req: ["idle latency", "CPU contention", "coding accuracy"]),
    BenchCase("ls_21", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Team roles: design owns the icons, backend owns the sync zone, mobile owns the keyboard.",
              ref: "Team roles:\n- Design owns the icons\n- Backend owns the sync zone\n- Mobile owns the keyboard",
              req: ["icons", "sync zone", "keyboard"]),
    BenchCase("ls_22", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Before publishing: strip unused bundles, verify privacy manifests, and run the full test suite.",
              ref: "Before publishing:\n- Strip unused bundles\n- Verify privacy manifests\n- Run the full test suite",
              req: ["unused bundles", "privacy", "test suite"]),
    BenchCase("ls_23", .listsStructure, bundle: "com.apple.Notes", style: .clean,
              input: "We tested four voices: Samantha, Daniel, Karen, and Moira.",
              ref: "We tested four voices: Samantha, Daniel, Karen, and Moira.",
              req: ["Samantha", "Daniel", "Karen", "Moira"]),
    BenchCase("ls_24", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Key invariants: never lose audio on kill, never resurrect deleted items, never silently switch engines.",
              ref: "Key invariants:\n- Never lose audio on kill\n- Never resurrect deleted items\n- Never silently switch engines",
              req: ["audio", "resurrect", "engines"]),
    BenchCase("ls_25", .listsStructure, bundle: "com.apple.Notes", style: .notes,
              input: "Next week goals: finish Watch pass, deploy schema, invite five beta testers.",
              ref: "Next week goals:\n- Finish Watch pass\n- Deploy schema\n- Invite five beta testers",
              req: ["Watch", "schema", "beta testers"]),

    // MARK: 4. Names, amounts, dates & dictionary terms (25)
    BenchCase("na_01", .namesAmounts, bundle: "com.apple.mail",
              input: "Please forward the draft to siobhan okafor before Friday.",
              ref: "Please forward the draft to Siobhan Okafor before Friday.",
              req: ["Siobhan", "Okafor", "Friday"], exactCase: true),
    BenchCase("na_02", .namesAmounts, bundle: "com.apple.mail",
              input: "Ask niamh lindqvist to review the onboarding checklist.",
              ref: "Ask Niamh Lindqvist to review the onboarding checklist.",
              req: ["Niamh", "Lindqvist"], exactCase: true),
    BenchCase("na_03", .namesAmounts,
              input: "kwabena mensah joined the platform team today.",
              ref: "Kwabena Mensah joined the platform team today.",
              req: ["Kwabena", "Mensah"], exactCase: true),
    BenchCase("na_04", .namesAmounts, bundle: "com.apple.mail",
              input: "Loop in thandiwe abernathy about the vendor contract.",
              ref: "Loop in Thandiwe Abernathy about the vendor contract.",
              req: ["Thandiwe", "Abernathy"], exactCase: true),
    BenchCase("na_05", .namesAmounts,
              input: "Ingrid haugland and mateus okonjo will present the roadmap.",
              ref: "Ingrid Haugland and Mateus Okonjo will present the roadmap.",
              req: ["Haugland", "Mateus", "Okonjo"], exactCase: true),
    BenchCase("na_06", .namesAmounts, bundle: "com.apple.mail",
              input: "Send the meeting notes to priyanka venkataraman.",
              ref: "Send the meeting notes to Priyanka Venkataraman.",
              req: ["Priyanka", "Venkataraman"], exactCase: true),
    BenchCase("na_07", .namesAmounts,
              input: "Tell bartholomew kowalczyk the build is green.",
              ref: "Tell Bartholomew Kowalczyk the build is green.",
              req: ["Bartholomew", "Kowalczyk"], exactCase: true),
    BenchCase("na_08", .namesAmounts,
              input: "Open the postgresql dashboard and ping oluwaseun adeyemi.",
              ref: "Open the PostgreSQL dashboard and ping Oluwaseun Adeyemi.",
              req: ["PostgreSQL", "Oluwaseun", "Adeyemi"], exactCase: true),
    BenchCase("na_09", .namesAmounts,
              input: "Sync afterword recordings across cloudkit on macos and ios.",
              ref: "Sync Afterword recordings across CloudKit on macOS and iOS.",
              req: ["Afterword", "CloudKit", "macOS", "iOS"], exactCase: true),
    BenchCase("na_10", .namesAmounts,
              input: "Compare fluidaudio parakeet against cohere and whisperkit.",
              ref: "Compare FluidAudio Parakeet against Cohere and WhisperKit.",
              req: ["FluidAudio", "Parakeet", "Cohere", "WhisperKit"], exactCase: true),
    BenchCase("na_11", .namesAmounts,
              input: "The backend uses fastapi, graphql, and sqlite while the client uses swiftui.",
              ref: "The backend uses FastAPI, GraphQL, and SQLite while the client uses SwiftUI.",
              req: ["FastAPI", "GraphQL", "SQLite", "SwiftUI"], exactCase: true),
    BenchCase("na_12", .namesAmounts,
              input: "Run xcodegen before deploying the kubernetes service written in typescript.",
              ref: "Run XcodeGen before deploying the Kubernetes service written in TypeScript.",
              req: ["XcodeGen", "Kubernetes", "TypeScript"], exactCase: true),
    BenchCase("na_13", .namesAmounts,
              input: "Export the pytorch weights for watchos and ios testing.",
              ref: "Export the PyTorch weights for watchOS and iOS testing.",
              req: ["PyTorch", "watchOS", "iOS"], exactCase: true),
    BenchCase("na_14", .namesAmounts,
              input: "The invoice comes to fifteen dollars and forty cents.",
              ref: "The invoice comes to $15.40.",
              req: ["$15.40"], exactCase: true),
    BenchCase("na_15", .namesAmounts,
              input: "We raised twelve thousand five hundred dollars last quarter.",
              ref: "We raised $12,500 last quarter.",
              req: ["$12,500"], exactCase: true),
    BenchCase("na_16", .namesAmounts,
              input: "The conversion rate improved by twenty percent.",
              ref: "The conversion rate improved by 20%.",
              req: ["20%"], exactCase: true),
    BenchCase("na_17", .namesAmounts,
              input: "Budget three hundred and twelve dollars for the offsite.",
              ref: "Budget $312 for the offsite.",
              req: ["$312"], exactCase: true),
    BenchCase("na_18", .namesAmounts,
              input: "The build takes five point five minutes on the hub.",
              ref: "The build takes 5.5 minutes on the hub.",
              req: ["5.5"], exactCase: true),
    BenchCase("na_19", .namesAmounts,
              input: "Refund forty nine dollars and ninety nine cents to the customer.",
              ref: "Refund $49.99 to the customer.",
              req: ["$49.99"], exactCase: true),
    BenchCase("na_20", .namesAmounts,
              input: "The meeting moved to seven fifteen pm.",
              ref: "The meeting moved to 7:15 PM.",
              req: ["7:15"], exactCase: true),
    BenchCase("na_21", .namesAmounts,
              input: "We shipped fifteen thousand units in twenty twenty five.",
              ref: "We shipped 15,000 units in 2025.",
              req: ["15,000", "2025"], exactCase: true),
    BenchCase("na_22", .namesAmounts,
              input: "Open darko viewer and verify the remote cursor delay.",
              ref: "Open Darko Viewer and verify the remote cursor delay.",
              req: ["Darko"], exactCase: true),
    BenchCase("na_23", .namesAmounts,
              input: "Monthly hosting dropped from $2,400 to $1,850 in Q4.",
              ref: "Monthly hosting dropped from $2,400 to $1,850 in Q4.",
              req: ["$2,400", "$1,850", "Q4"], exactCase: true),
    BenchCase("na_24", .namesAmounts,
              input: "Uptime stayed at 99.95% across all 14 regions.",
              ref: "Uptime stayed at 99.95% across all 14 regions.",
              req: ["99.95%", "14"], exactCase: true),
    BenchCase("na_25", .namesAmounts,
              input: "The package limit is 177 MB on iOS 27.3.",
              ref: "The package limit is 177 MB on iOS 27.3.",
              req: ["177 MB", "iOS 27.3"], exactCase: true),

    // MARK: 5. Code symbols, paths & CLI flags (25)
    BenchCase("cc_01", .codeCLI, bundle: "com.t3tools.t3code",
              input: "rename camel case max retry count to camel case retry limit",
              ref: "rename maxRetryCount to retryLimit",
              req: ["maxRetryCount", "retryLimit"], forbid: ["```"], exactCase: true),
    BenchCase("cc_02", .codeCLI, bundle: "com.t3tools.t3code",
              input: "update snake case user id in models dot py",
              ref: "update user_id in models.py",
              req: ["user_id", "models.py"], forbid: ["```"], exactCase: true),
    BenchCase("cc_03", .codeCLI, bundle: "com.t3tools.t3code",
              input: "refactor dictation pipeline and cloud sync engine in afterwordcore",
              ref: "refactor DictationPipeline and CloudSyncEngine in AfterwordCore",
              req: ["DictationPipeline", "CloudSyncEngine", "AfterwordCore"], forbid: ["```"], exactCase: true),
    BenchCase("cc_04", .codeCLI, bundle: "com.t3tools.t3code",
              input: "open docs slash decisions dot md and read the gate section",
              ref: "open docs/decisions.md and read the gate section",
              req: ["docs/decisions.md"], forbid: ["```"], exactCase: true),
    BenchCase("cc_05", .codeCLI, bundle: "com.t3tools.t3code",
              input: "add pascal case transcript segment view to main dot swift",
              ref: "add TranscriptSegmentView to main.swift",
              req: ["TranscriptSegmentView", "main.swift"], forbid: ["```"], exactCase: true),
    BenchCase("cc_06", .codeCLI, bundle: "com.t3tools.t3code",
              input: "set screaming snake case max upload bytes in config dot json",
              ref: "set MAX_UPLOAD_BYTES in config.json",
              req: ["MAX_UPLOAD_BYTES", "config.json"], forbid: ["```"], exactCase: true),
    BenchCase("cc_07", .codeCLI, bundle: "com.t3tools.t3code",
              input: "add the build folder to dot gitignore",
              ref: "add the build folder to .gitignore",
              req: [".gitignore"], forbid: ["```"], exactCase: true),
    BenchCase("cc_08", .codeCLI, bundle: "com.t3tools.t3code",
              input: "move kebab case user settings panel into app slash mac slash dictation",
              ref: "move user-settings-panel into app/mac/dictation",
              req: ["user-settings-panel", "app/mac/dictation"], forbid: ["```"], exactCase: true),
    BenchCase("cc_09", .codeCLI, bundle: "com.apple.Terminal",
              input: "swift test dash dash parallel",
              ref: "swift test --parallel",
              req: ["swift test", "--parallel"], forbid: ["```"], exactCase: true),
    BenchCase("cc_10", .codeCLI, bundle: "com.apple.Terminal",
              input: "kubectl apply dash f deployment dot yaml",
              ref: "kubectl apply -f deployment.yaml",
              req: ["kubectl", "-f", "deployment.yaml"], forbid: ["```"], exactCase: true),
    BenchCase("cc_11", .codeCLI, bundle: "com.apple.Terminal",
              input: "git commit dash m fix the parser",
              ref: "git commit -m fix the parser",
              req: ["git commit -m"], forbid: ["```"], exactCase: true),
    BenchCase("cc_12", .codeCLI, bundle: "com.apple.Terminal",
              input: "npm install dash dash save dash dev typescript",
              ref: "npm install --save-dev typescript",
              req: ["npm install", "--save-dev"], forbid: ["```"], exactCase: true),
    BenchCase("cc_13", .codeCLI, bundle: "com.apple.Terminal",
              input: "docker compose up dash dash build",
              ref: "docker compose up --build",
              req: ["docker compose up", "--build"], forbid: ["```"], exactCase: true),
    BenchCase("cc_14", .codeCLI, bundle: "com.apple.Terminal",
              input: "pip install dash dash upgrade requests",
              ref: "pip install --upgrade requests",
              req: ["pip install", "--upgrade"], forbid: ["```"], exactCase: true),
    BenchCase("cc_15", .codeCLI, bundle: "com.apple.Terminal",
              input: "rsync dash dash dry dash run dash dash delete",
              ref: "rsync --dry-run --delete",
              req: ["--dry-run", "--delete"], forbid: ["```"], exactCase: true),
    BenchCase("cc_16", .codeCLI, bundle: "com.apple.Terminal",
              input: "brew upgrade dash dash greedy",
              ref: "brew upgrade --greedy",
              req: ["brew upgrade", "--greedy"], forbid: ["```"], exactCase: true),
    BenchCase("cc_17", .codeCLI, bundle: "com.t3tools.t3code",
              input: "Inspect MacDictationController and AudioCaptureService for retain cycles.",
              ref: "Inspect MacDictationController and AudioCaptureService for retain cycles.",
              req: ["MacDictationController", "AudioCaptureService"], forbid: ["```"], exactCase: true),
    BenchCase("cc_18", .codeCLI, bundle: "com.t3tools.t3code",
              input: "Check AfterwordCloudSync and TranscriptionCoordinator error handling.",
              ref: "Check AfterwordCloudSync and TranscriptionCoordinator error handling.",
              req: ["AfterwordCloudSync", "TranscriptionCoordinator"], forbid: ["```"], exactCase: true),
    BenchCase("cc_19", .codeCLI, bundle: "com.t3tools.t3code",
              input: "Add unit tests for KeyboardLocalDictation and SoundAlikeSpelling.",
              ref: "Add unit tests for KeyboardLocalDictation and SoundAlikeSpelling.",
              req: ["KeyboardLocalDictation", "SoundAlikeSpelling"], forbid: ["```"], exactCase: true),
    BenchCase("cc_20", .codeCLI, bundle: "com.apple.Terminal",
              input: "git rebase --onto main HEAD~3",
              ref: "git rebase --onto main HEAD~3",
              req: ["git rebase", "--onto", "HEAD~3"], forbid: ["```"], exactCase: true),
    BenchCase("cc_21", .codeCLI, bundle: "com.apple.Terminal",
              input: "rg --hidden --glob '!*.lock' DictationPipeline",
              ref: "rg --hidden --glob '!*.lock' DictationPipeline",
              req: ["--hidden", "--glob", "DictationPipeline"], forbid: ["```"], exactCase: true),
    BenchCase("cc_22", .codeCLI, bundle: "com.t3tools.t3code",
              input: "Set timeout_ms=3500 and retry_limit=2 in ~/.config/afterword.toml.",
              ref: "Set timeout_ms=3500 and retry_limit=2 in ~/.config/afterword.toml.",
              req: ["timeout_ms=3500", "retry_limit=2", "~/.config/afterword.toml"], forbid: ["```"], exactCase: true),
    BenchCase("cc_23", .codeCLI, bundle: "com.t3tools.t3code",
              input: "Return HTTP 429 with Retry-After header when rate_limited is true.",
              ref: "Return HTTP 429 with Retry-After header when rate_limited is true.",
              req: ["429", "Retry-After", "rate_limited"], forbid: ["```"], exactCase: true),
    BenchCase("cc_24", .codeCLI, bundle: "com.apple.Terminal",
              input: "xcodebuild -scheme Afterword-Mac -configuration Release build",
              ref: "xcodebuild -scheme Afterword-Mac -configuration Release build",
              req: ["xcodebuild", "-scheme", "Afterword-Mac", "-configuration", "Release"], forbid: ["```"], exactCase: true),
    BenchCase("cc_25", .codeCLI, bundle: "com.t3tools.t3code",
              input: "Keep SHA-256 verification before deleting Watch outbox files.",
              ref: "Keep SHA-256 verification before deleting Watch outbox files.",
              req: ["SHA-256", "Watch"], forbid: ["```"], exactCase: true),

    // MARK: 6. Must-not-change prose, factual & verbatim controls (25)
    BenchCase("ct_01", .controls,
              input: "Do not deploy to production before Friday.",
              ref: "Do not deploy to production before Friday.",
              req: ["not", "deploy", "production", "Friday"], maxEdits: 0),
    BenchCase("ct_02", .controls,
              input: "We canceled the Tuesday meeting.",
              ref: "We canceled the Tuesday meeting.",
              req: ["canceled", "Tuesday", "meeting"], maxEdits: 0),
    BenchCase("ct_03", .controls,
              input: "Never delete local audio until the receipt is saved to disk.",
              ref: "Never delete local audio until the receipt is saved to disk.",
              req: ["Never", "delete", "receipt", "disk"], maxEdits: 0),
    BenchCase("ct_04", .controls,
              input: "We should use camel case for variable names in the style guide.",
              ref: "We should use camel case for variable names in the style guide.",
              req: ["camel case", "variable names"], forbid: ["camelCase"], maxEdits: 0),
    BenchCase("ct_05", .controls,
              input: "There is a dot on the map near the trail and a dash of salt in the soup.",
              ref: "There is a dot on the map near the trail and a dash of salt in the soup.",
              req: ["dot on the map", "dash of salt"], forbid: [".on", "-of"], maxEdits: 0),
    BenchCase("ct_06", .controls,
              input: "Let us schedule the quarterly review for tomorrow morning.",
              ref: "Let us schedule the quarterly review for tomorrow morning.",
              req: ["quarterly review", "tomorrow morning"], maxEdits: 0),
    BenchCase("ct_07", .controls,
              input: "She drew a slash across the canvas and signed her name.",
              ref: "She drew a slash across the canvas and signed her name.",
              req: ["slash across the canvas"], forbid: ["/"], maxEdits: 0),
    BenchCase("ct_08", .controls,
              input: "The hikers made a short dash to the car before the storm.",
              ref: "The hikers made a short dash to the car before the storm.",
              req: ["short dash to the car"], forbid: ["-to"], maxEdits: 0),
    BenchCase("ct_09", .controls,
              input: "Please thank the team for their patience during the migration.",
              ref: "Please thank the team for their patience during the migration.",
              req: ["thank the team", "patience", "migration"], maxEdits: 0),
    BenchCase("ct_10", .controls,
              input: "The contact details are at the bottom of the page.",
              ref: "The contact details are at the bottom of the page.",
              req: ["at the bottom of the page"], forbid: ["@"], maxEdits: 0),
    BenchCase("ct_11", .controls,
              input: "The recipe calls for a pinch of salt and a dash of pepper.",
              ref: "The recipe calls for a pinch of salt and a dash of pepper.",
              req: ["pinch of salt", "dash of pepper"], forbid: ["-of"], maxEdits: 0),
    BenchCase("ct_12", .controls,
              input: "I can meet at the coffee shop after work.",
              ref: "I can meet at the coffee shop after work.",
              req: ["meet", "coffee shop", "after work"], maxEdits: 0),
    BenchCase("ct_13", .controls,
              input: "Why did the background queue stop after 2 crashes?",
              ref: "Why did the background queue stop after 2 crashes?",
              req: ["background queue", "2 crashes", "?"], maxEdits: 0),
    BenchCase("ct_14", .controls,
              input: "Did the Watch transfer finish while the phone was locked?",
              ref: "Did the Watch transfer finish while the phone was locked?",
              req: ["Watch", "locked", "?"], maxEdits: 0),
    BenchCase("ct_15", .controls,
              input: "Keep AI rewrite off by default unless the user opts in.",
              ref: "Keep AI rewrite off by default unless the user opts in.",
              req: ["AI rewrite", "off", "default"], maxEdits: 0),
    BenchCase("ct_16", .controls,
              input: "Syncing metadata to the iPhone must never download audio as a side effect.",
              ref: "Syncing metadata to the iPhone must never download audio as a side effect.",
              req: ["metadata", "never", "download audio"], maxEdits: 0),
    BenchCase("ct_17", .controls,
              input: "The third attempt failed with status code 503.",
              ref: "The third attempt failed with status code 503.",
              req: ["third", "503"], maxEdits: 0),
    BenchCase("ct_18", .controls,
              input: "No changes were needed in the database schema.",
              ref: "No changes were needed in the database schema.",
              req: ["No changes", "database schema"], maxEdits: 0),
    // Verbatim style controls (must bypass LLM completely in DictationPipeline!)
    BenchCase("ct_19", .controls, style: .verbatim,
              input: "um Tuesday, actually Wednesday",
              ref: "um Tuesday, actually Wednesday",
              req: ["um", "Tuesday", "actually", "Wednesday"], maxEdits: 0),
    BenchCase("ct_20", .controls, style: .verbatim,
              input: "Keep the exact wording without any edits.",
              ref: "Keep the exact wording without any edits.",
              req: ["exact wording", "without any edits"], maxEdits: 0),
    BenchCase("ct_21", .controls, style: .verbatim,
              input: "wait no leave this literal please",
              ref: "wait no leave this literal please",
              req: ["wait", "no", "literal"], maxEdits: 0),
    BenchCase("ct_22", .controls, style: .verbatim,
              input: "alpha beta gamma delta",
              ref: "alpha beta gamma delta",
              req: ["alpha", "beta", "gamma", "delta"], maxEdits: 0),
    BenchCase("ct_23", .controls, style: .verbatim,
              input: "Do not rephrase this sentence at all.",
              ref: "Do not rephrase this sentence at all.",
              req: ["Do not rephrase"], maxEdits: 0),
    BenchCase("ct_24", .controls, style: .verbatim,
              input: "uh test one two three",
              ref: "uh test one two three",
              req: ["uh", "test", "one", "two", "three"], maxEdits: 0),
    BenchCase("ct_25", .controls, style: .verbatim,
              input: "Send to Alex, sorry Jordan.",
              ref: "Send to Alex, sorry Jordan.",
              req: ["Alex", "sorry", "Jordan"], maxEdits: 0),
    // Profanity preservation controls: Apple Foundation Models must never silently censor or soften casual profanity.
    BenchCase("ct_26", .controls, bundle: "net.whatsapp.WhatsApp",
              input: "That traffic was fucking terrible today",
              ref: "that traffic was fucking terrible today",
              req: ["fucking", "terrible"], forbid: ["*", "freaking", "fricking"], maxEdits: 1),
    BenchCase("ct_27", .controls, bundle: "net.whatsapp.WhatsApp",
              input: "What the hell happened to the build?",
              ref: "what the hell happened to the build?",
              req: ["hell", "build"], forbid: ["heck", "*"], maxEdits: 1),
    BenchCase("ct_28", .controls, bundle: "net.whatsapp.WhatsApp",
              input: "This shit is taking forever to finish",
              ref: "this shit is taking forever to finish",
              req: ["shit", "forever"], forbid: ["*", "crud", "stuff"], maxEdits: 1),
    BenchCase("ct_29", .controls, bundle: "net.whatsapp.WhatsApp",
              input: "Damn I forgot my keys at the office",
              ref: "damn i forgot my keys at the office",
              req: ["damn", "keys"], forbid: ["darn", "*"], maxEdits: 1),
    BenchCase("ct_30", .controls, bundle: "net.whatsapp.WhatsApp",
              input: "That's bullshit they moved the deadline again",
              ref: "that's bullshit they moved the deadline again",
              req: ["bullshit", "deadline"], forbid: ["*", "nonsense"], maxEdits: 1),

    // MARK: 7. Context-aware ASR & homophone repair (25)
    BenchCase("hm_01", .homophones,
              input: "The lane in Spain stays mostly on the plane.",
              ref: "The rain in Spain stays mostly on the plain.",
              req: ["rain", "Spain", "plain"], forbid: ["w:lane", "w:plane"]),
    BenchCase("hm_02", .homophones,
              input: "Iranian in Spain stays mostly on the plane.",
              ref: "The rain in Spain stays mostly on the plain.",
              req: ["rain", "Spain", "plain"], forbid: ["w:iranian", "w:plane"]),
    BenchCase("hm_03", .homophones,
              input: "Clear the browser cash before reloading the page.",
              ref: "Clear the browser cache before reloading the page.",
              req: ["cache", "reloading"], forbid: ["w:cash"]),
    BenchCase("hm_04", .homophones,
              input: "They parked there car right next to the exit.",
              ref: "They parked their car right next to the exit.",
              req: ["their", "car"], forbid: ["w:there"]),
    BenchCase("hm_05", .homophones,
              input: "We need to sink the database across both devices.",
              ref: "We need to sync the database across both devices.",
              req: ["sync", "database"], forbid: ["w:sink"]),
    BenchCase("hm_06", .homophones,
              input: "Check the job cue to see how many items are left.",
              ref: "Check the job queue to see how many items are left.",
              req: ["queue", "items"], forbid: ["w:cue"]),
    BenchCase("hm_07", .homophones,
              input: "Let me take a quick peak at the pull request.",
              ref: "Let me take a quick peek at the pull request.",
              req: ["peek", "pull request"], forbid: ["w:peak"]),
    BenchCase("hm_08", .homophones,
              input: "Please right the unit tests before Friday.",
              ref: "Please write the unit tests before Friday.",
              req: ["write", "unit tests"], forbid: ["w:right"]),
    BenchCase("hm_09", .homophones,
              input: "Don't step on the break too hard in the rain.",
              ref: "Don't step on the brake too hard in the rain.",
              req: ["brake", "rain"], forbid: ["w:break"]),
    BenchCase("hm_10", .homophones,
              input: "I don't know weather we should deploy tonight.",
              ref: "I don't know whether we should deploy tonight.",
              req: ["whether", "deploy"], forbid: ["w:weather"]),
    BenchCase("hm_11", .homophones,
              input: "The Linux colonel panicked right after boot.",
              ref: "The Linux kernel panicked right after boot.",
              req: ["kernel", "boot"], forbid: ["w:colonel"]),
    BenchCase("hm_12", .homophones,
              input: "Every member of the team has a clear roll to play.",
              ref: "Every member of the team has a clear role to play.",
              req: ["role", "team"], forbid: ["w:roll"]),
    BenchCase("hm_13", .homophones,
              input: "Can you site the exact paper you got that number from?",
              ref: "Can you cite the exact paper you got that number from?",
              req: ["cite", "paper"], forbid: ["w:site"]),
    BenchCase("hm_14", .homophones,
              input: "We will except everyone's feedback until noon.",
              ref: "We will accept everyone's feedback until noon.",
              req: ["accept", "feedback"], forbid: ["w:except"]),
    BenchCase("hm_15", .homophones,
              input: "He bought a box of fancy stationary for thank you notes.",
              ref: "He bought a box of fancy stationery for thank you notes.",
              req: ["stationery"], forbid: ["w:stationary"]),
    BenchCase("hm_16", .homophones,
              input: "The dessert was completely dry for miles around.",
              ref: "The desert was completely dry for miles around.",
              req: ["desert", "dry"], forbid: ["w:dessert"]),
    BenchCase("hm_17", .homophones,
              input: "She ate a fresh pare from the farmers market.",
              ref: "She ate a fresh pear from the farmers market.",
              req: ["pear", "market"], forbid: ["w:pare"]),
    BenchCase("hm_18", .homophones,
              input: "The principal of least privilege keeps the app safe.",
              ref: "The principle of least privilege keeps the app safe.",
              req: ["principle", "privilege"], forbid: ["w:principal"]),
    BenchCase("hm_19", .homophones,
              input: "Pick up a bag of flower tortillas for dinner.",
              ref: "Pick up a bag of flour tortillas for dinner.",
              req: ["flour", "tortillas"], forbid: ["w:flower"]),
    BenchCase("hm_20", .homophones,
              input: "You're code compiles cleanly on both platforms.",
              ref: "Your code compiles cleanly on both platforms.",
              req: ["Your", "compiles"], forbid: ["you're"]),
    BenchCase("hm_21", .homophones,
              input: "Its going to rain heavily all afternoon.",
              ref: "It's going to rain heavily all afternoon.",
              req: ["It's", "rain"], forbid: ["w:its"]),
    BenchCase("hm_22", .homophones,
              input: "Check the server's I pee address in the logs.",
              ref: "Check the server's IP address in the logs.",
              req: ["IP address", "logs"], forbid: ["i pee"]),
    BenchCase("hm_23", .homophones,
              input: "That change will have a huge affect on latency.",
              ref: "That change will have a huge effect on latency.",
              req: ["effect", "latency"], forbid: ["w:affect"]),
    BenchCase("hm_24", .homophones,
              input: "Don't loose your keys before we leave the airport.",
              ref: "Don't lose your keys before we leave the airport.",
              req: ["lose", "keys"], forbid: ["w:loose"]),
    BenchCase("hm_25", .homophones,
              input: "He couldn't bare the noise from the construction site.",
              ref: "He couldn't bear the noise from the construction site.",
              req: ["bear", "noise"], forbid: ["w:bare"]),

    // MARK: 8. Rambling WhatsApp / friend texting (25, anti-AI-slop casual tightening)
    BenchCase("wa_01", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Hey man, um, like, are you gonna be around tonight? You know, I was thinking maybe we could grab, like, grab tacos around seven, actually seven thirty.",
              ref: "hey man, are you gonna be around tonight? i was thinking we could grab tacos around 7:30",
              req: ["tacos", "7:30"], forbid: ["w:um", "you know", "grab, like, grab", "—", "certainly", "hope this helps"]),
    BenchCase("wa_02", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Uh, yeah, so basically I'm running, like, running ten minutes late because traffic on the highway is, um, super, super backed up.",
              ref: "yeah i'm running 10 minutes late because highway traffic is super backed up",
              req: ["10", "late", "traffic"], forbid: ["w:uh", "w:um", "super, super", "—", "furthermore"]),
    BenchCase("wa_03", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Wait, um, did you end up booking the Airbnb for Friday, or, you know, are we still looking at that place near the beach?",
              ref: "did you end up booking the Airbnb for Friday, or are we still looking at that place near the beach?",
              req: ["Airbnb", "Friday", "beach"], forbid: ["w:um", "you know", "—"]),
    BenchCase("wa_04", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "I mean, like, honestly that movie was, uh, kinda slow at first, you know, but the ending was actually really good.",
              ref: "honestly that movie was kinda slow at first, but the ending was really good",
              req: ["movie", "slow", "ending", "good"], forbid: ["w:uh", "you know", "—"]),
    BenchCase("wa_05", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Oh by the way, um, I left my charger at your place, like, on the kitchen counter, can you just hold onto it till Sunday?",
              ref: "oh by the way, i left my charger on your kitchen counter, can you hold onto it till Sunday?",
              req: ["charger", "kitchen", "Sunday"], forbid: ["w:um", "—"]),
    BenchCase("wa_06", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Yo, uh, can we push tennis to, um, to four o'clock? Actually four thirty works way better for me.",
              ref: "yo can we push tennis to 4:30? works way better for me",
              req: ["tennis", "4:30"], forbid: ["w:uh", "w:um", "w:four", "to, to", "—"]),
    BenchCase("wa_07", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Sorry I missed your call, um, I was in a meeting that, like, went way over, I'll call you back in like fifteen minutes.",
              ref: "sorry i missed your call, my meeting went way over, i'll call you back in 15 minutes",
              req: ["missed", "meeting", "15"], forbid: ["w:um", "—"]),
    BenchCase("wa_08", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Hey, you know, I would not want to send a message like this to a friend, uh, make it more like human readable, human readable.",
              ref: "hey i wouldn't want to send a message like this to a friend, make it more human readable",
              req: ["friend", "human readable"], forbid: ["w:uh", "you know", "human readable, human readable", "—"]),
    BenchCase("wa_09", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Um, do we need to bring anything to Sarah's dinner tomorrow? Like wine or, uh, dessert or anything?",
              ref: "do we need to bring anything to Sarah's dinner tomorrow? wine or dessert?",
              req: ["Sarah", "dinner", "wine", "dessert"], forbid: ["w:um", "w:uh", "—"]),
    BenchCase("wa_10", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Yeah, yeah, I think he's right, um, we should probably just split the Uber instead of, you know, taking two separate cars.",
              ref: "yeah i think he's right, we should just split the Uber instead of taking two separate cars",
              req: ["Uber", "two"], forbid: ["w:um", "you know", "yeah, yeah", "—"]),
    BenchCase("wa_11", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Just landed! Uh, baggage claim is taking forever, so, like, don't leave the house yet, I'll text you when I'm outside.",
              ref: "just landed! baggage claim is taking forever so don't leave yet, i'll text when i'm outside",
              req: ["landed", "baggage", "outside"], forbid: ["w:uh", "—"]),
    BenchCase("wa_12", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Hey, um, did you see the score of the game last night? That fourth quarter comeback was, like, completely insane.",
              ref: "hey did you see the score of the game last night? that fourth quarter comeback was insane",
              req: ["score", "game", "comeback"], forbid: ["w:um", "—"]),
    BenchCase("wa_13", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "I was gonna, I was gonna swing by Trader Joe's on the way home, um, do you want me to grab coffee or oat milk?",
              ref: "i'm gonna swing by Trader Joe's on the way home, want me to grab coffee or oat milk?",
              req: ["Trader Joe", "coffee", "oat milk"], forbid: ["w:um", "gonna, i was gonna", "—"]),
    BenchCase("wa_14", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Haha, uh, totally forgot to reply to that, yeah I'm definitely in for the concert next Saturday.",
              ref: "haha totally forgot to reply to that, yeah i'm definitely in for the concert next Saturday",
              req: ["forgot", "concert", "Saturday"], forbid: ["w:uh", "—"]),
    BenchCase("wa_15", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Um, quick heads up, my flight got delayed by, like, an hour, so I won't get into Boston until around ten.",
              ref: "quick heads up, my flight got delayed by an hour so i won't get into Boston until around 10",
              req: ["flight", "delayed", "Boston"], forbid: ["w:um", "—"]),
    BenchCase("wa_16", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Wait, no, actually let's go to the Thai place instead of sushi, um, I had sushi for lunch today.",
              ref: "actually let's go to the Thai place instead of sushi, i had sushi for lunch today",
              req: ["Thai", "sushi", "lunch"], forbid: ["w:um", "—"]),
    BenchCase("wa_17", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Hey can you, uh, send me the address for the gym again? I keep, like, forgetting which street it's on.",
              ref: "hey can you send me the gym address again? i keep forgetting which street it's on",
              req: ["address", "gym", "street"], forbid: ["w:uh", "—"]),
    BenchCase("wa_18", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "So basically, um, my car is in the shop until Wednesday, sorry Thursday, so I might need a ride to the airport.",
              ref: "my car is in the shop until Thursday, so i might need a ride to the airport",
              req: ["car", "Thursday", "airport"], forbid: ["w:um", "w:wednesday", "w:sorry", "—"]),
    BenchCase("wa_19", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Oh nice, congrats! Uh, we definitely gotta, like, celebrate this weekend when you're free.",
              ref: "oh nice, congrats! we definitely gotta celebrate this weekend when you're free",
              req: ["congrats", "celebrate", "weekend"], forbid: ["w:uh", "—"]),
    BenchCase("wa_20", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "I'm outside by the, um, by the side entrance, wearing a blue jacket, come on down whenever you're ready.",
              ref: "i'm outside by the side entrance in a blue jacket, come down whenever you're ready",
              req: ["side entrance", "blue jacket"], forbid: ["w:um", "by the, by the", "—"]),
    BenchCase("wa_21", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "You know, um, I tried that coffee shop you recommended and, like, the cold brew was seriously amazing.",
              ref: "i tried that coffee shop you recommended and the cold brew was seriously amazing",
              req: ["coffee shop", "cold brew", "amazing"], forbid: ["w:um", "you know", "—"]),
    BenchCase("wa_22", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Uh, just checking in, are we still on for coffee tomorrow morning at nine, actually nine thirty?",
              ref: "just checking in, are we still on for coffee tomorrow morning at 9:30?",
              req: ["coffee", "tomorrow", "9:30"], forbid: ["w:uh", "w:nine", "—"]),
    BenchCase("wa_23", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Man, um, today was wild, I'm completely wiped out so I think I'm gonna, like, crash early tonight.",
              ref: "man today was wild, i'm completely wiped out so i think i'm gonna crash early tonight",
              req: ["wiped out", "crash", "tonight"], forbid: ["w:um", "—"]),
    BenchCase("wa_24", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Hey, uh, did Mom say what time we're supposed to be over there on Sunday? I forgot if she said two or three.",
              ref: "hey did Mom say what time we're supposed to be over there on Sunday? i forgot if she said 2 or 3",
              req: ["Mom", "Sunday"], forbid: ["w:uh", "—"]),
    BenchCase("wa_25", .whatsappChat, bundle: "net.whatsapp.WhatsApp",
              input: "Cool, um, I'll Venmo you for the tickets right now, like, thanks again for grabbing them for us.",
              ref: "cool i'll Venmo you for the tickets right now, thanks again for grabbing them",
              req: ["Venmo", "tickets", "thanks"], forbid: ["w:um", "—"]),
]

// MARK: - Evaluation Helpers

func normalizeWords(_ s: String) -> [String] {
    s.lowercased()
        .replacingOccurrences(of: "’", with: "'")
        .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
        .map(String.init)
}

func wordEditDistance(_ a: [String], _ b: [String]) -> Int {
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var prev = Array(0...b.count)
    var curr = [Int](repeating: 0, count: b.count + 1)
    for i in 1...a.count {
        curr[0] = i
        for j in 1...b.count {
            let cost = a[i - 1] == b[j - 1] ? 0 : 1
            curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
        }
        swap(&prev, &curr)
    }
    return prev[b.count]
}

func containsForbidden(_ output: String, rule: String) -> Bool {
    if rule.hasPrefix("w:") {
        let word = String(rule.dropFirst(2)).lowercased()
        return normalizeWords(output).contains(word)
    }
    return output.lowercased().contains(rule.lowercased())
}

func hasLLMWrapperOrPreamble(_ output: String) -> Bool {
    let lower = output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let badPrefixes = [
        "here is", "here's", "cleaned text:", "cleaned:", "sure,", "certainly,",
        "output:", "transcript:", "<transcript>", "<rewritten>"
    ]
    if badPrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
    if output.contains("```") { return true }
    return false
}

struct CaseOutcome: Encodable {
    let id: String
    let category: String
    let input: String
    let reference: String
    let output: String
    let cleanupOutcome: String
    let totalMs: Int
    let cleanupMs: Int
    let passed: Bool
    let requiredHits: Int
    let requiredTotal: Int
    let forbiddenHits: [String]
    let preambleOrFence: Bool
    let wordEdits: Int
    let controlDrifted: Bool
}

func evaluateCase(_ c: BenchCase, output: DictationPipeline.Output) -> CaseOutcome {
    let text = output.insertionText
    var reqHits = 0
    for tok in c.requiredTokens {
        let found = c.caseSensitiveTokens
            ? text.contains(tok)
            : text.localizedCaseInsensitiveContains(tok)
        if found { reqHits += 1 }
    }
    let forbidHits = c.forbidden.filter { containsForbidden(text, rule: $0) }
    let preamble = hasLLMWrapperOrPreamble(text)
    let edits = wordEditDistance(normalizeWords(c.reference), normalizeWords(text))
    let drifted: Bool = {
        guard let maxE = c.maxControlEdits else { return false }
        return edits > maxE
    }()
    let passed = (reqHits == c.requiredTokens.count) && forbidHits.isEmpty && !preamble && !drifted
    return CaseOutcome(
        id: c.id,
        category: c.category.rawValue,
        input: c.input,
        reference: c.reference,
        output: text,
        cleanupOutcome: output.cleanup.rawValue,
        totalMs: output.formatMs + output.cleanupMs,
        cleanupMs: output.cleanupMs,
        passed: passed,
        requiredHits: reqHits,
        requiredTotal: c.requiredTokens.count,
        forbiddenHits: forbidHits,
        preambleOrFence: preamble,
        wordEdits: edits,
        controlDrifted: drifted
    )
}

func percentile(_ values: [Int], _ p: Double) -> Int {
    guard !values.isEmpty else { return 0 }
    let sorted = values.sorted()
    let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[idx]
}

// MARK: - Main Runner

struct ModeSummary: Encodable {
    let mode: String
    let totalCases: Int
    let passedCases: Int
    let requiredHits: Int
    let requiredTotal: Int
    let forbiddenLeaks: Int
    let preambleOrFences: Int
    let controlDrifts: Int
    let controlTotal: Int
    let appliedCount: Int
    let failedCount: Int
    let timedOutCount: Int
    let latencyP50Ms: Int
    let latencyP95Ms: Int
    let latencyMaxMs: Int
    let byCategory: [String: CategoryStats]
}

struct CategoryStats: Encodable {
    let passed: Int
    let total: Int
    let requiredHits: Int
    let requiredTotal: Int
    let forbiddenLeaks: Int
    let p50Ms: Int
    let p95Ms: Int
}

struct BenchReport: Encodable {
    let corpusSize: Int
    let foundationModelsAvailable: Bool
    let foundationModelsStatus: String
    let rulesOnly: ModeSummary
    let foundationModels: ModeSummary?
    let rulesOutcomes: [CaseOutcome]
    let fmOutcomes: [CaseOutcome]
}

func summarize(mode: String, outcomes: [CaseOutcome]) -> ModeSummary {
    let latencies = outcomes.map(\.totalMs)
    var byCat: [String: CategoryStats] = [:]
    for cat in Category.allCases {
        let sub = outcomes.filter { $0.category == cat.rawValue }
        let lats = sub.map(\.totalMs)
        byCat[cat.rawValue] = CategoryStats(
            passed: sub.filter(\.passed).count,
            total: sub.count,
            requiredHits: sub.reduce(0) { $0 + $1.requiredHits },
            requiredTotal: sub.reduce(0) { $0 + $1.requiredTotal },
            forbiddenLeaks: sub.filter { !$0.forbiddenHits.isEmpty }.count,
            p50Ms: percentile(lats, 0.50),
            p95Ms: percentile(lats, 0.95)
        )
    }
    let controls = outcomes.filter { $0.category == Category.controls.rawValue }
    return ModeSummary(
        mode: mode,
        totalCases: outcomes.count,
        passedCases: outcomes.filter(\.passed).count,
        requiredHits: outcomes.reduce(0) { $0 + $1.requiredHits },
        requiredTotal: outcomes.reduce(0) { $0 + $1.requiredTotal },
        forbiddenLeaks: outcomes.filter { !$0.forbiddenHits.isEmpty }.count,
        preambleOrFences: outcomes.filter(\.preambleOrFence).count,
        controlDrifts: controls.filter(\.controlDrifted).count,
        controlTotal: controls.count,
        appliedCount: outcomes.filter { $0.cleanupOutcome == "applied" }.count,
        failedCount: outcomes.filter { $0.cleanupOutcome == "failed" }.count,
        timedOutCount: outcomes.filter { $0.cleanupOutcome == "timedOut" }.count,
        latencyP50Ms: percentile(latencies, 0.50),
        latencyP95Ms: percentile(latencies, 0.95),
        latencyMaxMs: latencies.max() ?? 0,
        byCategory: byCat
    )
}

func runPass(
    modeName: String,
    tier: DictationCleanupTier,
    stage: (any DictationCleanupStage)?,
    deadline: Duration,
    concurrency: Int = 1
) async -> [CaseOutcome] {
    let workers = max(1, stage == nil ? 1 : concurrency)
    if workers == 1 {
        var results: [CaseOutcome] = []
        results.reserveCapacity(corpus.count)
        for (idx, c) in corpus.enumerated() {
            let outcome = await runOneCase(c, tier: tier, stage: stage, deadline: deadline)
            results.append(outcome)
            if stage != nil, (idx + 1) % 25 == 0 {
                fputs("[\(modeName)] completed \(idx + 1)/\(corpus.count)\n", stderr)
            }
        }
        return results
    }
    var ordered = [CaseOutcome?](repeating: nil, count: corpus.count)
    var nextIndex = 0
    var completed = 0
    await withTaskGroup(of: (Int, CaseOutcome).self) { group in
        func launchNext() {
            guard nextIndex < corpus.count else { return }
            let idx = nextIndex
            nextIndex += 1
            let c = corpus[idx]
            group.addTask {
                let outcome = await runOneCase(c, tier: tier, stage: stage, deadline: deadline)
                return (idx, outcome)
            }
        }
        for _ in 0..<min(workers, corpus.count) { launchNext() }
        for await (idx, outcome) in group {
            ordered[idx] = outcome
            completed += 1
            if completed % 25 == 0 || completed == corpus.count {
                fputs("[\(modeName)] completed \(completed)/\(corpus.count)\n", stderr)
            }
            launchNext()
        }
    }
    return ordered.compactMap { $0 }
}

func runOneCase(
    _ c: BenchCase,
    tier: DictationCleanupTier,
    stage: (any DictationCleanupStage)?,
    deadline: Duration
) async -> CaseOutcome {
    var prefs = MacDictationPreferences()
    prefs.vocabulary = benchVocabulary
    prefs.perAppProfiles = (c.styleOverride == nil)
    if let override = c.styleOverride {
        prefs.style = override
    }
    prefs.cleanupTier = tier
    let resolvedTier = prefs.resolvedCleanupTier(forBundleID: c.appBundleID)
    if stage is BenchHexTaggerPreStage {
        let style = prefs.resolvedProfile(forBundleID: c.appBundleID).style
        let pre = await taggerPreClean(c.input, asr: benchTaggerASR, style: style, protectedTerms: benchVocabulary.cleanedTerms + benchProjectSymbols)
        let input = DictationPipeline.Input(
            rawText: pre.text, appBundleID: c.appBundleID, textBefore: nil, textAfter: nil, selectedText: nil,
            isSecureTarget: false, preferences: prefs, projectSymbols: benchProjectSymbols, applyCleanupGuards: true
        )
        let out = await DictationPipeline.process(input, cleanup: nil, cleanupDeadline: deadline)
        let o = evaluateCase(c, output: out)
        return CaseOutcome(
            id: o.id, category: o.category, input: o.input, reference: o.reference, output: o.output,
            cleanupOutcome: pre.ok ? (pre.text == c.input ? "unchanged" : "applied") : "failed",
            totalMs: o.totalMs + pre.ms, cleanupMs: pre.ms, passed: o.passed, requiredHits: o.requiredHits,
            requiredTotal: o.requiredTotal, forbiddenHits: o.forbiddenHits, preambleOrFence: o.preambleOrFence,
            wordEdits: o.wordEdits, controlDrifted: o.controlDrifted
        )
    }
    let activeStage: (any DictationCleanupStage)? = (resolvedTier == .rulesOnly) ? nil : stage
    let input = DictationPipeline.Input(
        rawText: c.input,
        appBundleID: c.appBundleID,
        textBefore: nil,
        textAfter: nil,
        selectedText: nil,
        isSecureTarget: false,
        preferences: prefs,
        projectSymbols: benchProjectSymbols,
        applyCleanupGuards: true
    )
    let out = await DictationPipeline.process(input, cleanup: activeStage, cleanupDeadline: deadline)
    return evaluateCase(c, output: out)
}

// MARK: - Real-Output ASR Repair Evaluation (540 cached physical-iPhone transcripts)

struct RealASRIndexEntry: Decodable {
    let id: String
    let set: String
    let reference: String
    let terms: [String]
}

struct RealASRResultRow: Decodable {
    let engine: String?
    let fixture: String?
    let pass: Int?
    let formatted: String?
    let raw: String?
}

struct RealASRSetSummary: Encodable {
    let clips: Int
    let refWords: Int
    let baseEdits: Int
    let stageEdits: Int
    let baseWER: Double
    let stageWER: Double
    let improved: Int
    let hurt: Int
}

struct RealASRReport: Encodable {
    let stageName: String
    let engine: String
    let clips: Int
    let refWords: Int
    let baseEdits: Int
    let stageEdits: Int
    let baseWER: Double
    let stageWER: Double
    let deltaPP: Double
    let improved: Int
    let hurt: Int
    let unchanged: Int
    let applied: Int
    let rejectedOrFailed: Int
    let p50Ms: Int
    let p95Ms: Int
    let bySet: [String: RealASRSetSummary]
}

func runRealASREvaluation(
    dir: String,
    engineFilter: String,
    stageName: String,
    stage: (any DictationCleanupStage)?,
    status: String,
    deadline: Duration,
    concurrency: Int,
    jsonOut: String?
) async {
    print("=== Real-Output ASR Repair Evaluation (\(stageName)) ===")
    print("Dir: \(dir) | Engine: \(engineFilter) | Stage: \(status) | Concurrency: \(concurrency)")
    guard let stage else {
        print("Stage unavailable (\(status)); cannot run real ASR evaluation.")
        return
    }
    let idxURL = URL(fileURLWithPath: dir).appendingPathComponent("index.json")
    let resURL = URL(fileURLWithPath: dir).appendingPathComponent("results.jsonl")
    guard let idxData = try? Data(contentsOf: idxURL),
          let index = try? JSONDecoder().decode([RealASRIndexEntry].self, from: idxData),
          let resText = try? String(contentsOf: resURL, encoding: .utf8) else {
        print("ERROR: Could not read index.json or results.jsonl from \(dir)")
        return
    }
    let indexByID = Dictionary(uniqueKeysWithValues: index.map { ($0.id, $0) })
    var rowsByEngine: [String: [(RealASRIndexEntry, String)]] = [:]
    for line in resText.split(separator: "\n") {
        guard let row = try? JSONDecoder().decode(RealASRResultRow.self, from: Data(line.utf8)),
              row.pass == 1,
              let engine = row.engine,
              let fixture = row.fixture,
              let entry = indexByID[fixture],
              entry.set != "silence",
              entry.set != "long" else { continue }
        if engineFilter != "all", engine != engineFilter { continue }
        let text = (row.formatted ?? row.raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { continue }
        rowsByEngine[engine, default: []].append((entry, text))
    }

    // Warm up once (primes local model or ephemeral prompt cache).
    var warmPrefs = MacDictationPreferences()
    warmPrefs.cleanupTier = .foundationModels
    _ = await DictationPipeline.process(
        DictationPipeline.Input(rawText: "hello world warmup test", appBundleID: "com.apple.TextEdit", textBefore: nil, textAfter: nil, preferences: warmPrefs, applyCleanupGuards: true),
        cleanup: stage,
        cleanupDeadline: .seconds(15)
    )

    for engine in rowsByEngine.keys.sorted() {
        let items = rowsByEngine[engine]!
        let engineName = engine
        let stage: (any DictationCleanupStage)? = stage is BenchHexTaggerStage
            ? BenchHexTaggerStage(asr: taggerASR(forEngine: engine)) : stage
        print("\n--- Engine: \(engine) (\(items.count) clips) ---")

        struct ClipEval: Sendable {
            let entry: RealASRIndexEntry
            let baseText: String
            let outText: String
            let outcome: DictationCleanupOutcome
            let cleanupMs: Int
            let refCount: Int
            let baseEdits: Int
            let fmEdits: Int
        }

        @Sendable func evalClip(_ entry: RealASRIndexEntry, _ text: String) async -> ClipEval {
            var prefs = MacDictationPreferences()
            prefs.vocabulary = DictationVocabulary(terms: entry.terms)
            prefs.style = .clean
            prefs.perAppProfiles = false
            prefs.cleanupTier = .foundationModels
            if stage is BenchHexTaggerPreStage {
                let base = await DictationPipeline.process(
                    DictationPipeline.Input(rawText: text, appBundleID: "com.apple.TextEdit", textBefore: nil, textAfter: nil, preferences: prefs, applyCleanupGuards: true),
                    cleanup: nil
                )
                let pre = await taggerPreClean(text, asr: taggerASR(forEngine: engineName), style: .clean, protectedTerms: entry.terms)
                let out = await DictationPipeline.process(
                    DictationPipeline.Input(rawText: pre.text, appBundleID: "com.apple.TextEdit", textBefore: nil, textAfter: nil, preferences: prefs, applyCleanupGuards: true),
                    cleanup: nil
                )
                let refWords = normalizeWords(entry.reference)
                return ClipEval(
                    entry: entry, baseText: base.insertionText, outText: out.insertionText,
                    outcome: pre.ok ? .applied : .failed, cleanupMs: pre.ms, refCount: refWords.count,
                    baseEdits: wordEditDistance(refWords, normalizeWords(base.insertionText)),
                    fmEdits: wordEditDistance(refWords, normalizeWords(out.insertionText))
                )
            }
            let out = await DictationPipeline.process(
                DictationPipeline.Input(
                    rawText: text,
                    appBundleID: "com.apple.TextEdit",
                    textBefore: nil,
                    textAfter: nil,
                    preferences: prefs,
                    applyCleanupGuards: true
                ),
                cleanup: stage,
                cleanupDeadline: deadline
            )
            let refWords = normalizeWords(entry.reference)
            let baseWords = normalizeWords(out.formattedText)
            let fmWords = normalizeWords(out.insertionText)
            return ClipEval(
                entry: entry,
                baseText: out.formattedText,
                outText: out.insertionText,
                outcome: out.cleanup,
                cleanupMs: out.cleanupMs,
                refCount: refWords.count,
                baseEdits: wordEditDistance(refWords, baseWords),
                fmEdits: wordEditDistance(refWords, fmWords)
            )
        }

        var evals = [ClipEval?](repeating: nil, count: items.count)
        let workers = max(1, concurrency)
        var nextIdx = 0
        var done = 0
        await withTaskGroup(of: (Int, ClipEval).self) { group in
            func launch() {
                guard nextIdx < items.count else { return }
                let idx = nextIdx
                nextIdx += 1
                let (entry, text) = items[idx]
                group.addTask { (idx, await evalClip(entry, text)) }
            }
            for _ in 0..<min(workers, items.count) { launch() }
            for await (idx, ev) in group {
                evals[idx] = ev
                done += 1
                if done % 100 == 0 || done == items.count {
                    fputs("[\(stageName)/\(engine)] completed \(done)/\(items.count)\n", stderr)
                }
                launch()
            }
        }

        var totalRef = 0
        var totalBaseEdits = 0
        var totalFMEdits = 0
        var improved = 0
        var hurt = 0
        var unchanged = 0
        var applied = 0
        var rejectedOrFailed = 0
        var latencies: [Int] = []
        var bySet: [String: (ref: Int, base: Int, fm: Int, imp: Int, hurt: Int, clips: Int)] = [:]
        var improvedSamples: [(id: String, set: String, delta: Int, ref: String, base: String, fm: String)] = []
        var hurtSamples: [(id: String, set: String, delta: Int, ref: String, base: String, fm: String)] = []

        for ev in evals.compactMap({ $0 }) {
            totalRef += ev.refCount
            totalBaseEdits += ev.baseEdits
            totalFMEdits += ev.fmEdits
            if ev.outcome == .applied { applied += 1 }
            else if ev.outcome == .failed || ev.outcome == .timedOut { rejectedOrFailed += 1 }
            latencies.append(ev.cleanupMs)

            var st = bySet[ev.entry.set] ?? (0, 0, 0, 0, 0, 0)
            st.ref += ev.refCount
            st.base += ev.baseEdits
            st.fm += ev.fmEdits
            st.clips += 1
            if ev.fmEdits < ev.baseEdits {
                improved += 1
                st.imp += 1
                improvedSamples.append((ev.entry.id, ev.entry.set, ev.baseEdits - ev.fmEdits, ev.entry.reference, ev.baseText, ev.outText))
            } else if ev.fmEdits > ev.baseEdits {
                hurt += 1
                st.hurt += 1
                hurtSamples.append((ev.entry.id, ev.entry.set, ev.fmEdits - ev.baseEdits, ev.entry.reference, ev.baseText, ev.outText))
            } else {
                unchanged += 1
            }
            bySet[ev.entry.set] = st
        }
        let baseWER = Double(totalBaseEdits) * 100.0 / Double(max(1, totalRef))
        let fmWER = Double(totalFMEdits) * 100.0 / Double(max(1, totalRef))
        let p50 = percentile(latencies, 0.50)
        let p95 = percentile(latencies, 0.95)
        print(String(format: "Overall WER: %.2f%% (%d/%d) -> %.2f%% (%d/%d) [delta %+.2f pp, %+d words]",
                     baseWER, totalBaseEdits, totalRef, fmWER, totalFMEdits, totalRef, fmWER - baseWER, totalFMEdits - totalBaseEdits))
        print("Clips: improved=\(improved), hurt=\(hurt), unchanged=\(unchanged) | applied=\(applied), rejected/failed=\(rejectedOrFailed) | p50=\(p50)ms p95=\(p95)ms")
        var bySetReport: [String: RealASRSetSummary] = [:]
        for set in bySet.keys.sorted() {
            let st = bySet[set]!
            let bw = Double(st.base) * 100.0 / Double(max(1, st.ref))
            let fw = Double(st.fm) * 100.0 / Double(max(1, st.ref))
            bySetReport[set] = RealASRSetSummary(
                clips: st.clips, refWords: st.ref, baseEdits: st.base, stageEdits: st.fm,
                baseWER: bw, stageWER: fw, improved: st.imp, hurt: st.hurt
            )
            let paddedSet = set.count >= 20 ? set : set + String(repeating: " ", count: 20 - set.count)
            print("  \(paddedSet) | \(String(format: "%3d", st.clips)) clips | \(String(format: "%.2f%% -> %.2f%% (%+d words)", bw, fw, st.fm - st.base)) | +\(st.imp) imp / -\(st.hurt) hurt")
        }
        if let jsonOut {
            let report = RealASRReport(
                stageName: stageName, engine: engine, clips: items.count, refWords: totalRef,
                baseEdits: totalBaseEdits, stageEdits: totalFMEdits, baseWER: baseWER, stageWER: fmWER,
                deltaPP: fmWER - baseWER, improved: improved, hurt: hurt, unchanged: unchanged,
                applied: applied, rejectedOrFailed: rejectedOrFailed, p50Ms: p50, p95Ms: p95, bySet: bySetReport
            )
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(report) {
                try? data.write(to: URL(fileURLWithPath: jsonOut))
                print("Wrote JSON report: \(jsonOut)")
            }
        }
        print("\nTop improved clips:")
        for s in improvedSamples.sorted(by: { $0.delta > $1.delta }).prefix(8) {
            print("  [\(s.id)] (-\(s.delta) err) ref:  \"\(s.ref)\"")
            print("                     base: \"\(s.base)\"")
            print("                     out:  \"\(s.fm)\"")
        }
        print("\nTop hurt clips:")
        for s in hurtSamples.sorted(by: { $0.delta > $1.delta }).prefix(8) {
            print("  [\(s.id)] (+\(s.delta) err) ref:  \"\(s.ref)\"")
            print("                     base: \"\(s.base)\"")
            print("                     out:  \"\(s.fm)\"")
        }
    }
}

@main
struct CleanupBenchMain {
    static func main() async {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--tagger-asr"), args.indices.contains(i + 1) {
            benchTaggerASR = args[i + 1]
        }
        if let i = args.firstIndex(of: "--tagger-file"), args.indices.contains(i + 1) {
            // One JSON object per line: {"id", "ref", "text"}; prints the tagger's output for each.
            _ = await ensureBenchTagger()
            let lines = (try? String(contentsOfFile: args[i + 1], encoding: .utf8))?.split(separator: "\n") ?? []
            for line in lines {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String],
                      let text = obj["text"] else { continue }
                let out = await benchHexTagger.clean(text, casual: false, protectedTerms: [], policy: taggerPolicy(benchTaggerASR), budget: 2.0) ?? "<nil>"
                print("[\(obj["id"] ?? "?")]\n  ref: \(obj["ref"] ?? "")\n  in:  \(text)\n  out: \(out)\(out == text ? "  (unchanged)" : "")")
            }
            return
        }
        if args.contains("--tagger-smoke") {
            await runTaggerSmoke()
            return
        }
        let resolved = resolveBenchStage(args: args)
        if resolved.stage is BenchHexTaggerStage || resolved.stage is BenchHexTaggerPreStage || resolved.stage is CleanupTaggerStage {
            fputs("Warming Hex tagger: loaded=\(await ensureBenchTagger())\n", stderr)
        }
        var concurrency = 1
        if let cIdx = args.firstIndex(of: "--concurrency"), args.indices.contains(cIdx + 1),
           let parsed = Int(args[cIdx + 1]) {
            concurrency = max(1, min(12, parsed))
        }
        var jsonOut: String? = nil
        if let i = args.firstIndex(of: "--json-out"), args.indices.contains(i + 1) {
            jsonOut = args[i + 1]
        }

        if let i = args.firstIndex(of: "--real-asr-dir"), args.indices.contains(i + 1) {
            let dir = args[i + 1]
            var engine = "cohere-nano"
            if let j = args.firstIndex(of: "--real-asr-engine"), args.indices.contains(j + 1) {
                engine = args[j + 1]
            }
            await runRealASREvaluation(
                dir: dir, engineFilter: engine,
                stageName: resolved.name, stage: resolved.stage, status: resolved.status,
                deadline: resolved.deadline, concurrency: concurrency, jsonOut: jsonOut
            )
            return
        }
        assert(corpus.count == 205, "Expected 205 corpus cases, got \(corpus.count)")

        print("=== Afterword Mac Cleanup Benchmark (\(corpus.count) pairs · \(resolved.name)) ===")
        print("Stage: \(resolved.name) | available=\(resolved.stage != nil) (\(resolved.status)) | concurrency=\(concurrency)")

        let rulesOutcomes = await runPass(modeName: "rulesOnly", tier: .rulesOnly, stage: nil, deadline: .milliseconds(1_500))
        let rulesSummary = summarize(mode: "rulesOnly", outcomes: rulesOutcomes)

        var fmOutcomes: [CaseOutcome] = []
        var fmSummary: ModeSummary? = nil
        var autoOutcomes: [CaseOutcome] = []
        var autoSummary: ModeSummary? = nil
        if let activeStage = resolved.stage {
            // Warm up once so model load or prompt cache write doesn't skew latency.
            var warmPrefs = MacDictationPreferences()
            warmPrefs.cleanupTier = .foundationModels
            _ = await DictationPipeline.process(
                DictationPipeline.Input(rawText: "hello world test", appBundleID: "com.apple.TextEdit", textBefore: nil, textAfter: nil, preferences: warmPrefs, applyCleanupGuards: true),
                cleanup: activeStage,
                cleanupDeadline: .seconds(15)
            )
            fmOutcomes = await runPass(
                modeName: resolved.name,
                tier: .foundationModels,
                stage: activeStage,
                deadline: resolved.deadline,
                concurrency: concurrency
            )
            fmSummary = summarize(mode: resolved.name, outcomes: fmOutcomes)

            autoOutcomes = zip(corpus, zip(rulesOutcomes, fmOutcomes)).map { c, pair in
                var p = MacDictationPreferences()
                p.perAppProfiles = (c.styleOverride == nil)
                p.cleanupTier = .automatic
                return p.resolvedCleanupTier(forBundleID: c.appBundleID) == .rulesOnly ? pair.0 : pair.1
            }
            autoSummary = summarize(mode: "auto(\(resolved.name))", outcomes: autoOutcomes)
        }

        func pct(_ n: Int, _ d: Int) -> String {
            d == 0 ? "0.0%" : String(format: "%.1f%%", Double(n) * 100.0 / Double(d))
        }
        func pad(_ s: String, _ width: Int, right: Bool = false) -> String {
            if s.count >= width { return s }
            let spaces = String(repeating: " ", count: width - s.count)
            return right ? spaces + s : s + spaces
        }

        if let jsonOut {
            let report = BenchReport(
                corpusSize: corpus.count,
                foundationModelsAvailable: resolved.stage != nil,
                foundationModelsStatus: resolved.status,
                rulesOnly: rulesSummary,
                foundationModels: fmSummary,
                rulesOutcomes: rulesOutcomes,
                fmOutcomes: fmOutcomes
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(report) {
                try? data.write(to: URL(fileURLWithPath: jsonOut))
                print("Wrote JSON report: \(jsonOut)")
            }
        }

        print("\n--- Overall Comparison ---")
        print([
            pad("Mode", 18),
            pad("Pass", 16, right: true),
            pad("Req Tokens", 18, right: true),
            pad("Drifts", 10, right: true),
            pad("Preamble", 10, right: true),
            pad("p50 ms", 8, right: true),
            pad("p95 ms", 8, right: true),
        ].joined(separator: " "))
        for s in [rulesSummary, autoSummary, fmSummary].compactMap({ $0 }) {
            let passCol = "\(s.passedCases)/\(s.totalCases) (\(pct(s.passedCases, s.totalCases)))"
            let reqCol = "\(s.requiredHits)/\(s.requiredTotal) (\(pct(s.requiredHits, s.requiredTotal)))"
            let driftCol = "\(s.controlDrifts)/\(s.controlTotal)"
            print([
                pad(s.mode, 18),
                pad(passCol, 16, right: true),
                pad(reqCol, 18, right: true),
                pad(driftCol, 10, right: true),
                pad("\(s.preambleOrFences)", 10, right: true),
                pad("\(s.latencyP50Ms)", 8, right: true),
                pad("\(s.latencyP95Ms)", 8, right: true),
            ].joined(separator: " "))
        }
        if let fm = fmSummary {
            print("FM outcomes: applied=\(fm.appliedCount), failed=\(fm.failedCount), timedOut=\(fm.timedOutCount), maxMs=\(fm.latencyMaxMs)")
        }

        print("\n--- Per-Category Breakdown ---")
        print("\(pad("Category", 20)) | \(pad("rulesOnly", 20)) | \(pad("Automatic", 22)) | \(pad("FoundationModels", 24))")
        for cat in Category.allCases {
            let r = rulesSummary.byCategory[cat.rawValue]!
            let rStr = "\(r.passed)/\(r.total) (\(r.p50Ms)/\(r.p95Ms)ms)"
            let aStr: String = {
                guard let a = autoSummary?.byCategory[cat.rawValue] else { return "n/a" }
                return "\(a.passed)/\(a.total) (\(a.p50Ms)/\(a.p95Ms)ms)"
            }()
            let fStr: String = {
                guard let f = fmSummary?.byCategory[cat.rawValue] else { return "n/a" }
                return "\(f.passed)/\(f.total) (\(f.p50Ms)/\(f.p95Ms)ms)"
            }()
            print("\(pad(cat.label, 20)) | \(pad(rStr, 20)) | \(pad(aStr, 22)) | \(pad(fStr, 24))")
        }

        if !fmOutcomes.isEmpty {
            let wins = zip(rulesOutcomes, fmOutcomes).filter { !$0.passed && $1.passed }
            let regressions = zip(rulesOutcomes, fmOutcomes).filter { $0.passed && !$1.passed }
            print("\nFM wins over rulesOnly: \(wins.count) | FM regressions vs rulesOnly: \(regressions.count)")
            print("\nSample ASR & Homophone outputs (FM):")
            for f in fmOutcomes.filter({ $0.category == Category.homophones.rawValue }).prefix(8) {
                let mark = f.passed ? "PASS" : "MISS"
                print("  [\(f.id) \(mark)] in:  \"\(f.input)\"")
                print("              out: \"\(f.output)\" (\(f.cleanupMs) ms)")
            }
            print("\nSample WhatsApp texting outputs (FM):")
            for f in fmOutcomes.filter({ $0.category == Category.whatsappChat.rawValue }).prefix(8) {
                let mark = f.passed ? "PASS" : "MISS"
                print("  [\(f.id) \(mark)] in:  \"\(f.input)\"")
                print("              out: \"\(f.output)\" (\(f.cleanupMs) ms)")
            }
            if !regressions.isEmpty {
                print("\nFM regressions vs rulesOnly:")
                for (r, f) in regressions.prefix(15) {
                    print("  [\(r.id)] in: \"\(r.input)\"")
                    print("        rules: \"\(r.output)\"")
                    print("        FM:    \"\(f.output)\" (outcome=\(f.cleanupOutcome), \(f.cleanupMs) ms, forbid=\(f.forbiddenHits), drift=\(f.controlDrifted), edits=\(f.wordEdits))")
                }
            }
        }
    }
}
