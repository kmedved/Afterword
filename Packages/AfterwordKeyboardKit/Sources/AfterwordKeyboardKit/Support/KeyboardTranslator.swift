import AfterwordCore
import Foundation
import os

/// What the 中 key translates with. The keyboard extension and the app's Keyboard Sandbox both
/// use `KeyboardTranslator`; tests give the keys their own.
@MainActor
public protocol KeyboardTranslating: AnyObject {
    /// English → Mandarin, as `settings` ask: the chosen cloud model, then (with the fallback on)
    /// Apple Foundation Models on the iPhone. Never throws: a failure keeps the English.
    func translate(_ text: String, settings: KeyboardTranslationSettings) async -> TranslationOutcome
    /// The Chinese that went in, back in English (Settings' optional read-back), or nil.
    func readBack(_ chinese: String, settings: KeyboardTranslationSettings) async -> String?
    /// Why the chosen cloud model's provider takes none of its keys. Nil while it takes one, or without any.
    func accountProblem(settings: KeyboardTranslationSettings) -> CloudFailure?
}

extension KeyboardTranslating {
    public func accountProblem(settings: KeyboardTranslationSettings) -> CloudFailure? { nil }
}

/// The 中 key's translator (DEC-19): the BYOK cloud model from Afterword's shared Keychain (the
/// same keys as cloud cleanup, never in the App Group or logs), with Apple Foundation Models on
/// the iPhone when there's no key, no connection, or the cloud reply fails or doesn't check out.
/// Only the message's text is sent, and only to the provider Settings names. Foundation Models
/// runs out of process (no model weights in the keyboard's memory), behind a memory check.
@MainActor
public final class KeyboardTranslator: KeyboardTranslating {
    static let cloudDeadline: Duration = .seconds(5)
    static let onDeviceDeadline: Duration = .seconds(5)
    /// Free memory a Foundation Models request needs in the keyboard (as cleanup's check).
    static let onDeviceMinimumBytes: UInt64 = 48 * 1024 * 1024

    private let client: CloudTextClient
    private let loadKeys: @MainActor (DictationCloudProvider) -> [CloudAPIKey]
    private let failures: CloudCleanupFailureStore
    /// Where its waits register: `TranslationPipeline.abortAll` (the keyboard hiding) ends them.
    private let registry: DictationCleanupDeadlineGate.Registry
    /// Diagnostics: engine, outcome and milliseconds, never text.
    public var log: ((String) -> Void)?

    public init(
        client: CloudTextClient = CloudTextClient(),
        loadKeys: @escaping @MainActor (DictationCloudProvider) -> [CloudAPIKey] = ProviderKeyStore.keys(for:),
        failures: CloudCleanupFailureStore = CloudCleanupFailureStore(defaults: KeyboardKitStorage.defaults),
        registry: DictationCleanupDeadlineGate.Registry = TranslationPipeline.registry
    ) {
        self.client = client
        self.loadKeys = loadKeys
        self.failures = failures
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

    public func accountProblem(settings: KeyboardTranslationSettings) -> CloudFailure? {
        CloudFailure(label: nil, refusals: CloudCleanupFailure.refusals(of: loadKeys(settings.model.provider), in: failures.active()))
    }

    private func cloudAttempt(_ settings: KeyboardTranslationSettings) -> TranslationAttempt {
        let model = settings.model
        let keys = loadKeys(model.provider)
        guard !keys.isEmpty else { return .unavailable("missing_key_\(model.provider.rawValue)") }
        let (client, failures) = (client, failures)
        let timeout = TimeInterval(Self.cloudDeadline.components.seconds)
        return TranslationAttempt(run: { prompt in
            try await failures.rotate(through: keys, asksPaused: true) { key in
                try await client.translate(prompt: prompt, model: model, apiKey: key.value, timeoutSeconds: timeout)
            }
        }, deadline: Self.cloudDeadline)
    }

    /// Apple Foundation Models, when this iPhone has it on, it writes this Chinese, and the
    /// keyboard has room for the request.
    static func onDeviceAttempt(_ settings: KeyboardTranslationSettings) -> TranslationAttempt {
        guard settings.onDeviceFallback else { return .unavailable("off") }
        if let why = AppleFoundationModels.unavailable(for: Locale(identifier: settings.script.languageTag)) {
            return .unavailable(why == .unsupportedLocale ? "unsupported_language" : why.rawValue)
        }
        // Zero means "no limit known" (the app, the simulator), as dictation cleanup reads it.
        let available = UInt64(os_proc_available_memory())
        if available != 0, available < onDeviceMinimumBytes { return .unavailable("low_memory") }
        return TranslationAttempt(run: { prompt in
            try await AppleFoundationModels.reply(system: prompt.system, user: prompt.user, temperature: 0.2)
        }, deadline: onDeviceDeadline)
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
