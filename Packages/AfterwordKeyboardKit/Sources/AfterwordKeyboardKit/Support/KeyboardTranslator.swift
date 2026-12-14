import AfterwordCore
import Foundation
import os
import Security
#if canImport(FoundationModels)
import FoundationModels
#endif

/// What the 中 key translates with. The keyboard extension and the app's Keyboard Sandbox both
/// use `KeyboardTranslator`; tests give the keys their own.
@MainActor
public protocol KeyboardTranslating: AnyObject {
    /// English → Mandarin, as `settings` ask: the chosen cloud model, then (with the fallback on)
    /// Apple Foundation Models on the iPhone. Never throws: a failure keeps the English.
    func translate(_ text: String, settings: KeyboardTranslationSettings) async -> TranslationOutcome
    /// The Chinese that went in, back in English (Settings' optional read-back), or nil.
    func readBack(_ chinese: String, settings: KeyboardTranslationSettings) async -> String?
}

/// The 中 key's translator (DEC-19): the BYOK cloud model from Afterword's shared Keychain (the
/// same keys as cloud cleanup, never in the App Group or logs), with Apple Foundation Models on
/// the iPhone when there's no key, no connection, or the cloud reply fails or doesn't check out.
/// Only the message's text is sent, and only to the provider Settings names. Foundation Models
/// runs out of process (no model weights in the keyboard's memory), behind a memory check.
@MainActor
public final class KeyboardTranslator: KeyboardTranslating {
    /// Afterword's BYOK keys (`PhoneKeychainStore`, `MacKeychainStore`): one service, one account
    /// per provider, in the shared access group.
    public static let keychainService = "com.kmedved.afterword.dictation"
    static let cloudDeadline: Duration = .seconds(5)
    static let onDeviceDeadline: Duration = .seconds(5)
    /// Free memory a Foundation Models request needs in the keyboard (as cleanup's check).
    static let onDeviceMinimumBytes: UInt64 = 48 * 1024 * 1024

    private let client: CloudTranslationClient
    private let loadKey: @MainActor (DictationCloudProvider) -> String?
    /// Where its waits register: `TranslationPipeline.abortAll` (the keyboard hiding) ends them.
    private let registry: DictationCleanupDeadlineGate.Registry
    /// Diagnostics: engine, outcome and milliseconds, never text.
    public var log: ((String) -> Void)?

    public init(
        client: CloudTranslationClient = CloudTranslationClient(),
        loadKey: @escaping @MainActor (DictationCloudProvider) -> String? = KeyboardTranslator.loadAPIKey(for:),
        registry: DictationCleanupDeadlineGate.Registry = TranslationPipeline.registry
    ) {
        self.client = client
        self.loadKey = loadKey
        self.registry = registry
    }

    public func translate(_ text: String, settings: KeyboardTranslationSettings) async -> TranslationOutcome {
        let outcome = await TranslationPipeline.run(
            source: text,
            settings: settings,
            cloud: cloudAttempt(settings),
            onDevice: Self.onDeviceAttempt(settings),
            registry: registry
        )
        log?(Self.logLine(outcome, settings: settings, characters: text.count))
        return outcome
    }

    public func readBack(_ chinese: String, settings: KeyboardTranslationSettings) async -> String? {
        let prompt = TranslationPromptBuilder.buildReadBack(chinese: chinese)
        let attempts = [cloudAttempt(settings), settings.onDeviceFallback ? Self.onDeviceAttempt(settings) : nil].compactMap { $0 }
        for attempt in attempts {
            guard let run = attempt.run else { continue }
            let raced = await DictationCleanupDeadlineGate.race(deadline: attempt.deadline, registry: registry) {
                try await run(prompt)
            }
            if case .value(.success(let raw)) = raced, let english = TranslationValidator.acceptReadBack(raw, chinese: chinese) {
                return english
            }
        }
        return nil
    }

    private func cloudAttempt(_ settings: KeyboardTranslationSettings) -> TranslationAttempt {
        let model = settings.model
        guard let key = loadKey(model.provider) else {
            return .unavailable("missing_key_\(model.provider.rawValue)")
        }
        let client = client
        let timeout = TimeInterval(Self.cloudDeadline.components.seconds)
        return TranslationAttempt(run: { prompt in
            try await client.translate(prompt: prompt, model: model, apiKey: key, timeoutSeconds: timeout)
        }, deadline: Self.cloudDeadline)
    }

    /// Apple Foundation Models, when this iPhone has it on, it writes this Chinese, and the
    /// keyboard has room for the request.
    static func onDeviceAttempt(_ settings: KeyboardTranslationSettings) -> TranslationAttempt {
        guard settings.onDeviceFallback else { return .unavailable("off") }
        #if canImport(FoundationModels)
        guard #available(iOS 26.0, macOS 26.0, *) else { return .unavailable("requires_ios26") }
        switch SystemLanguageModel.default.availability {
        case .available:
            break
        case .unavailable(let reason):
            let label: String = switch reason {
            case .appleIntelligenceNotEnabled: "apple_intelligence_off"
            case .deviceNotEligible: "device_not_eligible"
            case .modelNotReady: "model_not_ready"
            @unknown default: "unavailable"
            }
            return .unavailable(label)
        }
        guard SystemLanguageModel.default.supportsLocale(Locale(identifier: settings.script.languageTag)) else {
            return .unavailable("unsupported_language")
        }
        // Zero means "no limit known" (the app, the simulator), as dictation cleanup reads it.
        let available = UInt64(os_proc_available_memory())
        if available != 0, available < onDeviceMinimumBytes { return .unavailable("low_memory") }
        return TranslationAttempt(run: { prompt in
            let session = LanguageModelSession(instructions: prompt.system)
            let response = try await session.respond(to: prompt.user, options: GenerationOptions(temperature: 0.2))
            return response.content
        }, deadline: onDeviceDeadline)
        #else
        return .unavailable("no_framework")
        #endif
    }

    /// A key from the shared Keychain, or nil.
    public static func loadAPIKey(for provider: DictationCloudProvider) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: provider.keychainAccount,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (key?.isEmpty == false) ? key : nil
    }

    static func logLine(_ outcome: TranslationOutcome, settings: KeyboardTranslationSettings, characters: Int) -> String {
        switch outcome {
        case .translated(_, let engine, let ms):
            "translate: engine=\(engine.logName) ms=\(ms) chars=\(characters) script=\(settings.script.rawValue)"
        case .alreadyChinese: "translate: skipped=already_chinese"
        case .nothingToTranslate: "translate: skipped=nothing"
        case .tooLong: "translate: skipped=too_long chars=\(characters)"
        case .failed(let cloud, let onDevice):
            "translate: failed cloud=\(cloud ?? "-") onDevice=\(onDevice ?? "-") chars=\(characters)"
        }
    }
}
