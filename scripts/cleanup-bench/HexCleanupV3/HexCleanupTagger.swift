import Foundation

/// Public bench wrapper around Hex's `CleanupV3Engine` (CleanupTaggerV3.1, MIT-licensed
/// anomalyco/hex `ios/HEXMobile/CleanupV3`, copied verbatim apart from the UIKit memory-warning
/// hook). `asr` is Hex's ASR policy: "qwen3" (punctuated: Cohere, Whisper), "parakeet", "apple".
public final class HexCleanupTagger: @unchecked Sendable {
    private let engine: CleanupV3Engine

    public init(modelDirectory: URL? = nil) {
        let dir = modelDirectory ?? CleanupV3ModelStore.defaultDirectory
        engine = CleanupV3Engine(
            directory: dir,
            modelsDirectory: dir,
            usesDefaultDirectory: false,
            mayDownload: { false },
            observeMemoryWarnings: false
        )
    }

    public var isInstalled: Bool { engine.isInstalled }
    public var isLoaded: Bool { engine.isLoaded }

    /// Loads and warms the model on its serial queue; returns once loaded or after `timeout`.
    public func warm(timeout: TimeInterval = 30) async -> Bool {
        engine.prepare()
        let start = Date()
        while !engine.isLoaded, Date().timeIntervalSince(start) < timeout {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return engine.isLoaded
    }

    /// Hex's production call: per-dictation budget from `CleanupV3Budget` (350 ms warm first
    /// window). `budget` overrides it. Returns nil when the tagger fails open (deadline, error).
    public func clean(
        _ text: String,
        asr: String = "qwen3",
        casual: Bool = false,
        protectedTerms: [String] = [],
        budget: TimeInterval? = nil
    ) async -> String? {
        let engineKind: DictationEngine = switch asr {
        case "parakeet": .parakeetV2
        case "apple": .appleSpeech
        default: .cohereNano
        }
        let style: DictationStyle = casual ? .casual : .polished
        if let budget {
            return await engine.clean(text, engine: engineKind, style: style, protectedTerms: protectedTerms, within: budget)
        }
        return await engine.clean(text, engine: engineKind, style: style, protectedTerms: protectedTerms)
    }
}
