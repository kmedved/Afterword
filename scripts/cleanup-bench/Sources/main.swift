import AfterwordCore
import Foundation
import FoundationModels

// Dictation cleanup on 205 synthetic pairs (corpus.jsonl, no private data), through the shipping
// `DictationPipeline`: rules only, one cleanup stage, and what Automatic would do with that stage.
//
//   --stage fm|tagger-prod|<cloud model>   Apple Foundation Models (default), Fast Local (Hex's tagger), or a model the
//                                          apps offer (gemini-3.5-flash-lite, claude-sonnet-5-5, ...), with its key in
//                                          GEMINI_API_KEY, ANTHROPIC_API_KEY or OPENAI_API_KEY
//   --concurrency N                        Cases at once (1 to 12, default 1)
//   --json-out PATH                        Every case's output and score

// MARK: - Stages

struct AppleStage: DictationCleanupStage {
    let displayName = "On-Device AI"

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        let session = LanguageModelSession(instructions: built.systemPrompt)
        return withoutWrappers(try await session.respond(to: built.userPrompt, options: GenerationOptions(temperature: 0.1)).content)
    }
}

struct CloudStage: DictationCleanupStage {
    let config: DictationCloudCleanupConfig
    let apiKey: String
    var displayName: String { config.model.rawValue }

    func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        let built = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: false)
        return withoutWrappers(try await CloudCleanupClient().cleanup(prompt: built, apiKey: apiKey, config: config))
    }
}

/// The apps' own clean-up of a model's reply: no code fence, no tags echoed from the prompt.
func withoutWrappers(_ reply: String) -> String {
    var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    if text.hasPrefix("```"), text.hasSuffix("```"), lines.count >= 3 {
        text = lines.dropFirst().dropLast().joined(separator: "\n")
    }
    for tag in ["<transcript>", "</transcript>", "<rewritten>", "</rewritten>"] {
        text = text.replacingOccurrences(of: tag, with: "")
    }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The stage `--stage` names, or why it can't run here.
func resolveStage(_ name: String) async -> (stage: (any DictationCleanupStage)?, status: String, deadline: Duration) {
    switch name {
    case "fm":
        let availability = SystemLanguageModel.default.availability
        return (availability == .available ? AppleStage() : nil, "\(availability)", .milliseconds(3_500))
    case "tagger-prod":
        // The shipping stage exactly: punctuated policy, 200 ms tagger budget, fail-open. The pinned model
        // (30 MB, SHA-256 checked) is installed on first use.
        let environment = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: environment["AFTERWORD_CLEANUP_TAGGER_ROOT"]
            ?? NSHomeDirectory() + "/Library/Caches/afterword-hex-cleanup-tagger/root", isDirectory: true)
        let tagger = CleanupTagger(modelRoot: root, unloadsUnderMemoryPressure: false)
        do {
            if !tagger.isInstalled { try await CleanupTaggerModel.install(root: root) }
        } catch {
            return (nil, "Install failed: \(error.localizedDescription)", CleanupTaggerStage.deadline)
        }
        return await tagger.warm()
            ? (CleanupTaggerStage(tagger: tagger), "Ready (CleanupTaggerStage)", CleanupTaggerStage.deadline)
            : (nil, "The model did not load", CleanupTaggerStage.deadline)
    default:
        guard let model = DictationCloudModel(rawValue: name) else {
            let models = DictationCloudModel.allCases.map(\.rawValue).joined(separator: ", ")
            return (nil, "Unknown --stage \(name) (fm, tagger-prod, \(models))", .zero)
        }
        let variable = switch model.provider {
        case .google: "GEMINI_API_KEY"
        case .anthropic: "ANTHROPIC_API_KEY"
        case .openai: "OPENAI_API_KEY"
        }
        guard let key = ProcessInfo.processInfo.environment[variable], !key.isEmpty else {
            return (nil, "Missing \(variable)", .zero)
        }
        let config = DictationCloudCleanupConfig(model: model, timeoutMs: 10_000)
        return (CloudStage(config: config, apiKey: key), "Ready", .seconds(10))
    }
}

// MARK: - Corpus

enum Category: String, CaseIterable, Codable {
    case selfCorrection = "self_correction"
    case fillersStutters = "fillers_stutters"
    case listsStructure = "lists_structure"
    case namesAmounts = "names_amounts"
    case codeCLI = "code_cli"
    case controls
    case homophones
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

struct BenchCase: Decodable, Sendable {
    let id: String
    let category: Category
    /// TextEdit when missing.
    let bundle: String?
    /// Overrides the app's profile.
    let style: DictationStyle?
    let input: String
    let ref: String
    /// Must appear in the output (case-sensitive with `exactCase`).
    let req: [String]
    /// Must not appear: substrings, or whole words with a `w:` prefix.
    let forbid: [String]?
    let exactCase: Bool?
    /// Controls: the most words the output may differ from the reference by.
    let maxEdits: Int?

    static func corpus() throws -> [BenchCase] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../corpus.jsonl")
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(BenchCase.self, from: Data($0.utf8)) }
    }

    func preferences(_ tier: DictationCleanupTier) -> MacDictationPreferences {
        var prefs = MacDictationPreferences()
        prefs.vocabulary = benchVocabulary
        prefs.perAppProfiles = style == nil
        if let style { prefs.style = style }
        prefs.cleanupTier = tier
        return prefs
    }

    func resolvedTier(_ tier: DictationCleanupTier) -> DictationCleanupTier {
        preferences(tier).resolvedCleanupTier(forBundleID: bundle ?? "com.apple.TextEdit")
    }

    func run(_ stage: (any DictationCleanupStage)?, deadline: Duration) async -> CaseOutcome {
        let tier: DictationCleanupTier = stage == nil ? .rulesOnly : .foundationModels
        let output = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: input, appBundleID: bundle ?? "com.apple.TextEdit", textBefore: nil, textAfter: nil,
                preferences: preferences(tier), projectSymbols: benchProjectSymbols, applyCleanupGuards: true
            ),
            cleanup: resolvedTier(tier) == .rulesOnly ? nil : stage,
            cleanupDeadline: deadline
        )
        return CaseOutcome(self, output)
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

let benchProjectSymbols = [
    "DictationPipeline", "CloudSyncEngine", "TranscriptSegmentView",
    "MacDictationController", "AfterwordCloudSync", "AudioCaptureService",
    "KeyboardLocalDictation", "SoundAlikeSpelling", "TranscriptionCoordinator"
]

// MARK: - Scoring

func normalizedWords(_ text: String) -> [String] {
    text.lowercased().replacingOccurrences(of: "’", with: "'")
        .split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
}

func wordEdits(_ a: [String], _ b: [String]) -> Int {
    var previous = Array(0...b.count)
    for (i, word) in a.enumerated() {
        var current = [i + 1]
        for (j, other) in b.enumerated() {
            current.append(min(previous[j + 1] + 1, current[j] + 1, previous[j] + (word == other ? 0 : 1)))
        }
        previous = current
    }
    return previous[b.count]
}

func hasPreambleOrFence(_ output: String) -> Bool {
    let lower = output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return output.contains("```") || [
        "here is", "here's", "cleaned text:", "cleaned:", "sure,", "certainly,",
        "output:", "transcript:", "<transcript>", "<rewritten>"
    ].contains { lower.hasPrefix($0) }
}

struct CaseOutcome: Encodable, Sendable {
    let id: String
    let category: Category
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

    init(_ c: BenchCase, _ out: DictationPipeline.Output) {
        let text = out.insertionText, words = normalizedWords(text)
        id = c.id
        category = c.category
        input = c.input
        reference = c.ref
        output = text
        cleanupOutcome = out.cleanup.rawValue
        totalMs = out.formatMs + out.cleanupMs
        cleanupMs = out.cleanupMs
        requiredHits = c.req.filter { c.exactCase == true ? text.contains($0) : text.localizedCaseInsensitiveContains($0) }.count
        requiredTotal = c.req.count
        forbiddenHits = (c.forbid ?? []).filter { rule in
            rule.hasPrefix("w:") ? words.contains(rule.dropFirst(2).lowercased()) : text.lowercased().contains(rule.lowercased())
        }
        preambleOrFence = hasPreambleOrFence(text)
        wordEdits = AfterwordCleanupBench.wordEdits(normalizedWords(c.ref), words)
        controlDrifted = c.maxEdits.map { [wordEdits] in wordEdits > $0 } ?? false
        passed = requiredHits == requiredTotal && forbiddenHits.isEmpty && !preambleOrFence && !controlDrifted
    }
}

struct Summary: Encodable {
    let mode: String
    let totalCases: Int
    let passedCases: Int
    let requiredHits: Int
    let requiredTotal: Int
    let forbiddenLeaks: Int
    let preambleOrFences: Int
    let controlDrifts: Int
    let appliedCount: Int
    let failedCount: Int
    let timedOutCount: Int
    let latencyP50Ms: Int
    let latencyP95Ms: Int
    let latencyMaxMs: Int
    var byCategory: [String: Summary] = [:]

    init(_ mode: String, _ outcomes: [CaseOutcome], categories: Bool = true) {
        func count(_ test: (CaseOutcome) -> Bool) -> Int { outcomes.count(where: test) }
        let latencies = outcomes.map(\.totalMs).sorted()
        func percentile(_ p: Double) -> Int { latencies.isEmpty ? 0 : latencies[Int((Double(latencies.count - 1) * p).rounded())] }
        self.mode = mode
        totalCases = outcomes.count
        passedCases = count(\.passed)
        requiredHits = outcomes.map(\.requiredHits).reduce(0, +)
        requiredTotal = outcomes.map(\.requiredTotal).reduce(0, +)
        forbiddenLeaks = count { !$0.forbiddenHits.isEmpty }
        preambleOrFences = count(\.preambleOrFence)
        controlDrifts = count(\.controlDrifted)
        appliedCount = count { $0.cleanupOutcome == "applied" }
        failedCount = count { $0.cleanupOutcome == "failed" }
        timedOutCount = count { $0.cleanupOutcome == "timedOut" }
        latencyP50Ms = percentile(0.5)
        latencyP95Ms = percentile(0.95)
        latencyMaxMs = latencies.last ?? 0
        guard categories else { return }
        for category in Category.allCases {
            byCategory[category.rawValue] = Summary(mode, outcomes.filter { $0.category == category }, categories: false)
        }
    }

    var row: String {
        func share(_ n: Int, _ d: Int) -> String { String(format: "%d/%d (%.1f%%)", n, d, Double(n) * 100 / Double(max(1, d))) }
        return line([mode, share(passedCases, totalCases), share(requiredHits, requiredTotal), "\(controlDrifts)",
                     "\(preambleOrFences)", "\(latencyP50Ms)", "\(latencyP95Ms)"], widths: Self.widths)
    }

    static let widths = [30, 18, 18, 8, 10, 8, 8]
    static let header = line(["Mode", "Pass", "Req Tokens", "Drifts", "Preamble", "p50 ms", "p95 ms"], widths: widths)
}

/// The first column left-aligned, the rest right-aligned.
func line(_ columns: [String], widths: [Int]) -> String {
    zip(columns, widths).enumerated().map { index, column in
        let padding = String(repeating: " ", count: max(0, column.1 - column.0.count))
        return index == 0 ? column.0 + padding : padding + column.0
    }.joined(separator: " ")
}

struct BenchReport: Encodable {
    let stage: String
    let stageStatus: String
    let summaries: [Summary]
    let rulesOutcomes: [CaseOutcome]
    let stageOutcomes: [CaseOutcome]
}

// MARK: - Run

func runCorpus(_ corpus: [BenchCase], stage: (any DictationCleanupStage)?, deadline: Duration, concurrency: Int) async -> [CaseOutcome] {
    await withTaskGroup(of: (Int, CaseOutcome).self) { group in
        var outcomes = [CaseOutcome?](repeating: nil, count: corpus.count)
        var pending = corpus.enumerated().makeIterator()
        func start() {
            guard let (index, item) = pending.next() else { return }
            group.addTask { (index, await item.run(stage, deadline: deadline)) }
        }
        for _ in 0..<concurrency { start() }
        for await (index, outcome) in group {
            outcomes[index] = outcome
            start()
        }
        return outcomes.compactMap { $0 }
    }
}

func printSamples(_ title: String, _ outcomes: [CaseOutcome]) {
    print("\n\(title):")
    for outcome in outcomes.prefix(8) {
        print("  [\(outcome.id) \(outcome.passed ? "PASS" : "MISS")] in:  \"\(outcome.input)\"")
        print("              out: \"\(outcome.output)\" (\(outcome.cleanupMs) ms)")
    }
}

@main
struct CleanupBench {
    static func main() async throws {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        let corpus = try BenchCase.corpus()
        precondition(corpus.count == 205, "Expected 205 cases, got \(corpus.count)")
        let name = value("--stage") ?? "fm"
        let (stage, status, deadline) = await resolveStage(name)
        let concurrency = max(1, min(12, value("--concurrency").flatMap(Int.init) ?? 1))
        print("=== Afterword cleanup bench: \(corpus.count) pairs, \(name) (\(status)), concurrency \(concurrency) ===\n")

        let rules = await runCorpus(corpus, stage: nil, deadline: .zero, concurrency: 1)
        var staged: [CaseOutcome] = []
        var summaries = [Summary("rulesOnly", rules)]
        if let stage {
            // Warm up once so model load or prompt cache write doesn't skew latency.
            _ = await corpus[0].run(stage, deadline: .seconds(15))
            staged = await runCorpus(corpus, stage: stage, deadline: deadline, concurrency: concurrency)
            // Automatic runs the stage only in the apps it allows.
            let automatic = zip(corpus, zip(rules, staged)).map { item, outcome in
                item.resolvedTier(.automatic) == .rulesOnly ? outcome.0 : outcome.1
            }
            summaries += [Summary("auto(\(name))", automatic), Summary(name, staged)]
        }
        if let path = value("--json-out") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(BenchReport(
                stage: name, stageStatus: status, summaries: summaries, rulesOutcomes: rules, stageOutcomes: staged
            )).write(to: URL(fileURLWithPath: path))
        }

        print(Summary.header)
        for summary in summaries { print(summary.row) }
        if !staged.isEmpty, let summary = summaries.last {
            print("\(name): applied \(summary.appliedCount), failed \(summary.failedCount), timed out \(summary.timedOutCount), max \(summary.latencyMaxMs) ms")
        }
        let widths = [22] + summaries.map { max(18, $0.mode.count) }
        print("\n" + line(["Category (p50/p95 ms)"] + summaries.map(\.mode), widths: widths))
        for category in Category.allCases {
            print(line([category.label] + summaries.map { summary in
                let c = summary.byCategory[category.rawValue]!
                return "\(c.passedCases)/\(c.totalCases) (\(c.latencyP50Ms)/\(c.latencyP95Ms))"
            }, widths: widths))
        }

        guard !staged.isEmpty else { return }
        let regressions = zip(rules, staged).filter { $0.passed && !$1.passed }
        print("\nWins over rulesOnly: \(zip(rules, staged).filter { !$0.passed && $1.passed }.count); regressions: \(regressions.count)")
        for (before, after) in regressions.prefix(15) {
            print("  [\(before.id)] in: \"\(before.input)\"\n        rules: \"\(before.output)\"")
            print("        \(name): \"\(after.output)\" (\(after.cleanupOutcome), \(after.cleanupMs) ms, forbidden \(after.forbiddenHits), drifted \(after.controlDrifted), \(after.wordEdits) edits)")
        }
        printSamples("ASR and homophones", staged.filter { $0.category == .homophones })
        printSamples("WhatsApp texting", staged.filter { $0.category == .whatsappChat })
    }
}
