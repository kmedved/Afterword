import Foundation

/// English, the one language Afterword's keyboard types: the bundled typing model, swipe
/// kinematics, names, spellings and emoji index are English's. Hex's other layouts and their
/// rules are left out, so `scripts/sync-hex-keyboard.py` skips this file (see UPSTREAM.md).
enum KeyboardLanguage {
    /// The name of its resources (`en.hextm`, `en.names`, …), and what a saved correction carries.
    static let code = "en"
    /// `UIInputViewController.primaryLanguage`, so the host spells in it too.
    static let inputMode = "en-US"

    /// The major version of iOS, for where Apple's keyboard differs between versions
    /// (`KeyboardMetrics.appleRowsAreIOS26`). Tests set it.
    nonisolated(unsafe) static var systemMajorVersion = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

    static let letterRows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"].map { $0.map(String.init) }

    /// Letter keys held for more letters, as the system keyboard's long-press options for this
    /// language were observed (iOS 27.2 simulator: every key held for about 3 s with a real
    /// touch, the callout read from the accessibility tree). Base letter first, then the others
    /// as its callout shows them, read from the base's side: left to right on a left-hand key,
    /// right to left on a right-hand one, as Afterword's callout opens the other way there and so
    /// shows them in the same left-to-right order. A letter not listed holds nothing, as on the
    /// system keyboard.
    static let letterHolds: [String: [String]] = [
        "w": ["w", "ŵ"],
        "e": ["e", "ë", "é", "è", "ê", "ě", "ẽ", "ē", "ė", "ę"],
        "r": ["r", "ř"],
        "t": ["t", "ț", "ť", "þ"],
        "y": ["y", "ý", "ŷ", "ÿ"],
        "u": ["u", "ū", "ǔ", "û", "ù", "ú", "ü", "ũ", "ű", "ů", "ų"],
        "i": ["i", "ǐ", "î", "ì", "í", "ï", "ĩ", "ī", "ı", "į"],
        "o": ["o", "ô", "ò", "ó", "ö", "ǒ", "œ", "ø", "õ", "ō", "ő"],
        "a": ["a", "à", "á", "â", "ä", "ǎ", "æ", "ã", "å", "ā", "ă", "ą"],
        "s": ["s", "ß", "ş", "ș", "ś", "š"],
        "d": ["d", "ď", "ð"],
        "g": ["g", "ğ", "ġ"],
        "h": ["h", "ħ"],
        "k": ["k", "ķ"],
        "l": ["l", "ł", "ļ", "ľ"],
        "z": ["z", "ź", "ž", "ż"],
        "c": ["c", "ç", "ć", "č", "ċ"],
        "n": ["n", "ñ", "ń", "ņ", "ň"],
    ]

    /// Two-letter words common enough that autocorrect fixes a two-letter non-word one
    /// neighbouring key from one of them ("tk" -> "to"), commonest first.
    static let commonTwoLetterWords = [
        "to", "of", "in", "it", "is", "be", "as", "at", "so", "we", "he", "by", "or", "on",
        "do", "if", "me", "my", "up", "an", "go", "no", "us", "am",
    ]

    /// Each letter's (row, column) for autocorrect's neighbouring-key cost, with rows shifted as
    /// the keys are.
    static let keyCoordinates: [Character: (Double, Double)] = {
        var map: [Character: (Double, Double)] = [:]
        for (row, letters) in letterRows.enumerated() {
            for (column, letter) in letters.enumerated() {
                map[Character(letter)] = (Double(row), Double(column) + [0, 0.5, 1.5][row])
            }
        }
        return map
    }()
}
