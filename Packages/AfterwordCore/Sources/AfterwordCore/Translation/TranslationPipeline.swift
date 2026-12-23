import Foundation

/// Which engine a translation came from.
public enum TranslationEngine: Equatable, Sendable {
    case cloud(CloudTextModel)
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
            return .failure(Reason(text: CloudTextError.label(for: error)))
        case .deadline:
            return .failure(Reason(text: "timeout"))
        case .hidden:
            return .failure(Reason(text: "hidden"))
        }
    }
}
