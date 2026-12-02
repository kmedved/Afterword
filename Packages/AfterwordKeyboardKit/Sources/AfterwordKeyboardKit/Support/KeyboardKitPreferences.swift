import AfterwordCore
import Foundation

/// The shared `KeyboardPreferences` as the keyboard reads them: from the App Group bridge, or an
/// in-memory override (the app's Keyboard Sandbox and tests). Without either, the defaults.
@MainActor
public enum KeyboardKitPreferences {
    /// Set by a host that has no App Group bridge (or wants to preview unsaved settings).
    public static var override: KeyboardPreferences?
    /// Terms added from the strip without Full Access, kept for this process.
    private static var sessionTerms: [String] = []

    public static var current: KeyboardPreferences {
        var preferences = override ?? KeyboardKitStorage.bridge?.preferences ?? .default
        if !sessionTerms.isEmpty {
            preferences.vocabulary.terms += sessionTerms
        }
        return preferences
    }

    /// Adds `word` to the personal dictionary (in the App Group where the keyboard may write;
    /// otherwise for this session) and returns the terms the keys should use now.
    @discardableResult
    static func addTerm(_ word: String, alsoKeeping extra: [String]) -> [String] {
        if var preferences = override {
            preferences.addTerm(word)
            override = preferences
        } else if let bridge = KeyboardKitStorage.bridge {
            bridge.updatePreferences { $0.addTerm(word) }
            KeyboardBridgeSignal.preferences.post()
        } else {
            sessionTerms.append(word)
        }
        return DictationVocabulary(terms: current.vocabulary.terms + extra).cleanedTerms
    }

    /// Copies the typing switches Afterword's Keyboard settings edit (Autocorrect, Swipe typing,
    /// Haptics, Auto-capitalization) into the keys' own settings, writing only what changed.
    /// The keyboard calls it before each settings sync; the app calls it after saving.
    public static func applyTypingSettings(_ preferences: KeyboardPreferences? = nil) {
        let preferences = preferences ?? current
        let settings = FullKeyboardSettings()
        if settings.autocorrect != preferences.autocorrect { settings.autocorrect = preferences.autocorrect }
        if settings.swipeTyping != preferences.swipeTyping { settings.swipeTyping = preferences.swipeTyping }
        if settings.haptics != preferences.haptics { settings.haptics = preferences.haptics }
        if settings.autoCapitalization != preferences.autoCapitalization {
            settings.autoCapitalization = preferences.autoCapitalization
        }
    }
}
