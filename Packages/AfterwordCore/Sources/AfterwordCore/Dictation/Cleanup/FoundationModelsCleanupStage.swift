import Foundation
#if canImport(FoundationModels) && !os(watchOS)
import FoundationModels
#endif

/// Apple's on-device model, for dictation cleanup and the keyboard's translation. It runs in Apple's own process
/// (no weights in ours) and never touches the network.
public enum AppleFoundationModels {
    /// Why it can't write here now. The raw values are what logs and training records say.
    public enum Unavailable: String, Error {
        case requiresNewerSystem = "requires_ios26"
        case appleIntelligenceOff = "apple_intelligence_off"
        case deviceNotEligible = "device_not_eligible"
        case modelNotReady = "model_not_ready"
        case unsupportedLocale = "unsupported_locale"
        case other = "unavailable"
    }

    /// Nil when it can write, in `locale` if one is given.
    public static func unavailable(for locale: Locale? = nil) -> Unavailable? {
        #if canImport(FoundationModels) && !os(watchOS)
        guard #available(iOS 26.0, macOS 26.0, *) else { return .requiresNewerSystem }
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available: break
        case .unavailable(.appleIntelligenceNotEnabled): return .appleIntelligenceOff
        case .unavailable(.deviceNotEligible): return .deviceNotEligible
        case .unavailable(.modelNotReady): return .modelNotReady
        case .unavailable: return .other
        }
        if let locale, !model.supportsLocale(locale) { return .unsupportedLocale }
        return nil
        #else
        return .requiresNewerSystem
        #endif
    }

    public static func reply(system: String, user: String, temperature: Double) async throws -> String {
        #if canImport(FoundationModels) && !os(watchOS)
        if #available(iOS 26.0, macOS 26.0, *) {
            let session = LanguageModelSession(instructions: system)
            return try await session.respond(to: user, options: GenerationOptions(temperature: temperature)).content
        }
        #endif
        throw Unavailable.requiresNewerSystem
    }

    /// Loads the model while the user is still speaking.
    fileprivate static func prewarm(system: String) {
        #if canImport(FoundationModels) && !os(watchOS)
        if #available(iOS 26.0, macOS 26.0, *) { LanguageModelSession(instructions: system).prewarm() }
        #endif
    }
}

/// Dictation cleanup and Select-to-Rewrite with `AppleFoundationModels`. Its context window holds 4,096 tokens, so it
/// gets only the few words around the cursor, not the background a cloud model gets.
public struct FoundationModelsCleanupStage: DictationCleanupStage {
    private let includeSurroundingContext: Bool
    private let locale: Locale

    public init(includeSurroundingContext: Bool = false, locale: Locale? = nil) {
        self.includeSurroundingContext = includeSurroundingContext
        self.locale = locale ?? .current
    }

    public static func prewarm(
        style: DictationStyle,
        vocabulary: DictationVocabulary,
        customMode: DictationCustomMode? = nil,
        includeSurroundingContext: Bool = false,
        locale: Locale?
    ) {
        guard AppleFoundationModels.unavailable(for: locale ?? .current) == nil else { return }
        let request = DictationCleanupRequest(
            text: "", style: style, appBundleID: nil, vocabulary: vocabulary, customMode: customMode
        )
        AppleFoundationModels.prewarm(system: DictationCleanupPromptBuilder.build(
            request: request, includeSurroundingContext: includeSurroundingContext, isSmallModel: true
        ).systemPrompt)
    }

    public func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        if let why = AppleFoundationModels.unavailable(for: locale) { throw why }
        let prompt = DictationCleanupPromptBuilder.build(
            request: request, includeSurroundingContext: includeSurroundingContext, isSmallModel: true
        )
        return try await AppleFoundationModels.reply(system: prompt.systemPrompt, user: prompt.userPrompt, temperature: 0.1)
    }
}
