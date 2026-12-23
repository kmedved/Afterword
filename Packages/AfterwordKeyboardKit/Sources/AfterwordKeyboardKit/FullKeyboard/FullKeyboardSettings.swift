import Foundation

/// The keyboard's switches in the shared App Group: what Settings › Keyboard writes. Hex's other
/// switches are constants here (their defaults), so the code behind them is gone.
///
/// Without Full Access an iPhone may not let the keyboard read the App Group (the simulator
/// does), so every switch's default must work there.
@MainActor
struct FullKeyboardSettings {
    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = KeyboardKitStorage.defaults) {
        self.defaults = defaults
    }

    private func bool(_ key: String, _ fallback: Bool) -> Bool { defaults?.object(forKey: key) as? Bool ?? fallback }

    /// Settings › Keyboard › Auto-capitalization. On by default. Off, the keyboard never adds a
    /// capital you didn't type (unless it is your own spelling).
    var autoCapitalization: Bool {
        get { bool("settings.keyboardAutoCapitalization", true) }
        nonmutating set { defaults?.set(newValue, forKey: "settings.keyboardAutoCapitalization") }
    }

    /// Cautious autocorrect on space. On by default.
    var autocorrect: Bool {
        get { bool("settings.keyboardAutocorrect", true) }
        nonmutating set { defaults?.set(newValue, forKey: "settings.keyboardAutocorrect") }
    }

    /// A light tap under your finger for each key press. On by default.
    var haptics: Bool {
        get { bool("settings.keyboardHaptics", true) }
        nonmutating set { defaults?.set(newValue, forKey: "settings.keyboardHaptics") }
    }

    /// Settings › Keyboard › Swipe typing: slide through a word's letters to type it. On by default.
    var swipeTyping: Bool {
        get { bool("experiments.swipeTyping", true) }
        nonmutating set { defaults?.set(newValue, forKey: "experiments.swipeTyping") }
    }

    /// Settings › Labs › Comma and period keys (off by default): a comma just left of the space
    /// bar and a period just right of it, on the letters page in a text field.
    var commaPeriodKeys: Bool {
        get { bool("experiments.commaPeriodKeys", false) }
        nonmutating set { defaults?.set(newValue, forKey: "experiments.commaPeriodKeys") }
    }

    /// Settings › Labs › Punctuation on the period key (off by default): a held period on the
    /// letters page offers `?` and `!` too.
    var periodPunctuation: Bool {
        get { bool("experiments.periodPunctuation", false) }
        nonmutating set { defaults?.set(newValue, forKey: "experiments.periodPunctuation") }
    }

    /// Settings › Labs › Hold space to dictate (off by default): a still hold on the space bar
    /// starts a dictation where it moves the cursor, and letting go types no space.
    var holdSpaceDictates: Bool {
        get { bool("experiments.holdSpaceDictates", false) }
        nonmutating set { defaults?.set(newValue, forKey: "experiments.holdSpaceDictates") }
    }

    /// Smart context autocorrect: autocorrect also reads the sentence before the word, with a
    /// typing model the app downloads (`TypingLMModelStore`) and the keyboard runs
    /// (`KeyboardNeuralLM`). On by default on eligible iPhones.
    var smartContextAutocorrect: Bool {
        get { bool("experiments.smartContextAutocorrect", true) }
        nonmutating set { defaults?.set(newValue, forKey: "experiments.smartContextAutocorrect") }
    }

    /// Settings › Labs › Pull down to undo autocorrect (off by default; from Jex, MIT).
    var pullDownToUndoAutocorrect: Bool {
        get { bool("experiments.pullDownToUndoAutocorrect", false) }
        nonmutating set { defaults?.set(newValue, forKey: "experiments.pullDownToUndoAutocorrect") }
    }

    /// The bundled typing model: the word list, the decoder and swipes all read it.
    var typingModel: TypingDecoderModel? { TypingDecoderModel.bundled(KeyboardLanguage.english.rawValue) }
}
