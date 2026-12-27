#if !AFTERWORD_DISTRIBUTION
import Foundation

// MARK: - Clipboard Secret Filtering & Recency Tracking

/// Decides whether a short clipboard string is safe to pass as read-only `<clipboard_context>` to cleanup.
/// Rejects empty or long (>400 chars) text, known API keys/tokens/PEM blocks/JWTs/credentials, OTP codes,
/// and high-entropy password-like single tokens while preserving normal symbols, PR URLs, file paths,
/// commit SHAs, tickers, and error messages.
public enum ClipboardSecretFilter {
    public static let maxCharacters = 400

    private static let sensitivePrefixPatterns: [String] = [
        #"(?i)\bsk-(?:ant|proj|live|test|svcacct|admin)?[A-Za-z0-9_-]{16,}"#,
        #"\b(?:pk|rk)_(?:live|test)_[A-Za-z0-9]{16,}"#,
        #"\bwhsec_[A-Za-z0-9]{16,}"#,
        #"\bAIza[0-9A-Za-z_-]{20,}"#,
        #"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}"#,
        #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
        #"\bxox[baprs]-[0-9A-Za-z-]{16,}"#,
        #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#,
        #"\bglpat-[A-Za-z0-9_-]{16,}"#,
        #"\b(?:npm|pypi|hf|re|r8|gsk|tvly|fc)_[A-Za-z0-9_-]{16,}"#,
        #"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{8,}"#,
        #"-----BEGIN [A-Z0-9 ]*(?:PRIVATE KEY|RSA|EC|OPENSSH|PGP|CERTIFICATE)"#,
        #"(?i)\b(?:bearer|basic)\s+[A-Za-z0-9._~+/-]{16,}=*"#,
        #"\b(?:ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp\d+)\s+[A-Za-z0-9+/]{24,}"#,
        #"[A-Za-z][A-Za-z0-9+.-]*://[^\s/:@]+:[^\s/@]+@"#,
        #"(?i)\b[A-Z0-9_]*(?:API_KEY|SECRET|TOKEN|PASSWORD|PASSWD|PRIVATE_KEY|ACCESS_KEY|CLIENT_SECRET)\s*[:=]\s*\S{6,}"#,
        #"(?i)[?&](?:api_?key|access_?token|token|secret|password|passwd|auth|signature|sig|key)=[^\s&]{8,}"#,
    ]

    private static let compiledPatterns: [NSRegularExpression] = sensitivePrefixPatterns.compactMap {
        try? NSRegularExpression(pattern: $0)
    }

    private static let otpRegex = try? NSRegularExpression(pattern: #"^\d{3}[-\s]?\d{3}$|^\d{6,8}$"#)
    private static let longHexRegex = try? NSRegularExpression(pattern: #"^[0-9a-fA-F]{32,}$"#)

    /// Returns `nil` when `text` is nil, blank, longer than `maxCharacters`, or looks like a secret/password/token.
    public static func sanitizeForContext(_ text: String?) -> String? {
        guard let raw = text else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxCharacters else { return nil }
        guard !looksSensitive(trimmed) else { return nil }
        return trimmed
    }

    /// True if `text` looks like a password, API key, access token, private key, OTP code, or embedded credential.
    public static func looksSensitive(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let fullRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        for regex in compiledPatterns {
            if regex.firstMatch(in: trimmed, range: fullRange) != nil { return true }
        }
        if let otpRegex, otpRegex.firstMatch(in: trimmed, range: fullRange) != nil {
            return true
        }
        // Check single whitespace-free tokens (e.g. a standalone password or opaque secret).
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        if tokens.count == 1, let only = tokens.first {
            if isStandaloneSecretToken(only) { return true }
        } else {
            // In multi-word text, still catch embedded long opaque secrets (e.g. "token is <32-char random>").
            for token in tokens where token.count >= 24 && isHighEntropyOpaqueToken(token) {
                return true
            }
        }
        return false
    }

    private static func isStandaloneSecretToken(_ token: String) -> Bool {
        // URLs (already checked for user:pass@ and secret query params above) and filesystem paths are normal context,
        // and so is a name made of words, with or without a line number ("MacTextInserter.swift:183").
        if token.contains("/") || isMadeOfWords(token) { return false }
        let range = NSRange(token.startIndex..<token.endIndex, in: token)
        if let longHexRegex, longHexRegex.firstMatch(in: token, range: range) != nil {
            return true
        }
        let classes = characterClasses(token)
        // A password with all 4 character classes (upper + lower + digit + password punctuation).
        if (8...64).contains(token.count), classes.hasUpper, classes.hasLower, classes.hasDigit, classes.hasPasswordPunctuation {
            return true
        }
        // A longer token with at least 3 classes that looks random.
        if token.count >= 16, classes.count >= 3, !looksLikeTimestamp(token), shannonEntropy(token) >= 3.6 {
            return true
        }
        return isHighEntropyOpaqueToken(token)
    }

    /// Most of `token` is in runs of 4 or more letters, split where a capital starts a word: an identifier or a file
    /// name. A key's letters and digits are too mixed for that, and a word with digits and "!" after it is a password.
    private static func isMadeOfWords(_ token: String) -> Bool {
        guard token.rangeOfCharacter(from: CharacterSet(charactersIn: "!@#$%^&*=?~|\\")) == nil else { return false }
        var run = 0, inWords = 0
        for (previous, next) in zip([" "] + Array(token), Array(token) + [" "]) {
            let continues = next.isLetter && !(next.isUppercase && previous.isLowercase)
            if !continues {
                if run >= 4 { inWords += run }
                run = 0
            }
            if next.isLetter { run += 1 }
        }
        return inWords * 2 >= token.count
    }

    private static func isHighEntropyOpaqueToken(_ token: String) -> Bool {
        guard token.count >= 24, !token.contains("/"), !isMadeOfWords(token) else { return false }
        let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:?!\"'()[]{}"))
        guard trimmed.count >= 24 else { return false }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        if let longHexRegex, longHexRegex.firstMatch(in: trimmed, range: range) != nil {
            return true
        }
        let classes = characterClasses(trimmed)
        guard classes.count >= 3, !looksLikeTimestamp(trimmed) else { return false }
        return shannonEntropy(trimmed) >= 4.0
    }

    private struct CharClasses {
        var hasUpper = false
        var hasLower = false
        var hasDigit = false
        var hasSymbol = false
        var hasPasswordPunctuation = false

        var count: Int {
            (hasUpper ? 1 : 0) + (hasLower ? 1 : 0) + (hasDigit ? 1 : 0) + (hasSymbol ? 1 : 0)
        }
    }

    private static func characterClasses(_ text: String) -> CharClasses {
        let passwordPunct = CharacterSet(charactersIn: "!@#$%^&*+=~?`|\\;:")
        var classes = CharClasses()
        for scalar in text.unicodeScalars {
            if CharacterSet.uppercaseLetters.contains(scalar) {
                classes.hasUpper = true
            } else if CharacterSet.lowercaseLetters.contains(scalar) {
                classes.hasLower = true
            } else if CharacterSet.decimalDigits.contains(scalar) {
                classes.hasDigit = true
            } else {
                classes.hasSymbol = true
                if passwordPunct.contains(scalar) {
                    classes.hasPasswordPunctuation = true
                }
            }
        }
        return classes
    }

    private static func looksLikeTimestamp(_ token: String) -> Bool {
        token.hasPrefix("20") && token.contains("T") && token.contains("-") // 2026-12-26T15:09:53Z
    }

    private static func shannonEntropy(_ text: String) -> Double {
        guard !text.isEmpty else { return 0 }
        var freq: [Character: Int] = [:]
        for ch in text { freq[ch, default: 0] += 1 }
        let total = Double(text.count)
        return freq.values.reduce(0.0) { acc, count in
            let p = Double(count) / total
            return acc - p * log2(p)
        }
    }
}

/// When the owner last copied something, from the pasteboard's `changeCount`: the pasteboard itself doesn't say.
/// Afterword's own writes (a paste, and putting the clipboard back) aren't copies.
public struct ClipboardRecencyTracker: Sendable {
    public static let maxAge: TimeInterval = 5 * 60

    private var lastChangeCount: Int?
    private var copiedAt: Date?

    public init() {}

    /// Notes a change since the last look. What was there at the first look may be hours old.
    public mutating func observe(changeCount: Int, now: Date = Date()) {
        if let lastChangeCount, lastChangeCount != changeCount { copiedAt = now }
        lastChangeCount = changeCount
    }

    /// Notes a change Afterword made itself.
    public mutating func noteOwnWrite(changeCount: Int) {
        lastChangeCount = changeCount
    }

    public func isRecent(now: Date = Date()) -> Bool {
        copiedAt.map { (0...Self.maxAge).contains(now.timeIntervalSince($0)) } ?? false
    }
}

// MARK: - Text on screen

/// Finds what is on screen around a text field that holds little itself (a chat's messages above an empty composer), so
/// cleanup knows the names in it. Reads a window's Accessibility tree backwards from the field, as one reads up from an
/// empty composer, then on from it, and gives up at its deadline with what it has. Never reads a secure field.
public enum WindowTextContextCollector {
    /// A field with this much text around the cursor says enough itself.
    public static let surroundingShortThreshold = 200
    public static let maxCharacters = 600
    public static let timeout: Duration = .milliseconds(25)

    /// What the walk needs to know of an element, read in one go.
    public struct Node<Element> {
        public var role: String?
        public var subrole: String?
        public var children: [Element]
        /// False for one scrolled out of its window.
        public var isOnScreen: Bool

        public init(role: String?, subrole: String? = nil, children: [Element] = [], isOnScreen: Bool = true) {
            self.role = role
            self.subrole = subrole
            self.children = children
            self.isOnScreen = isOnScreen
        }
    }

    public static func shouldWalk(textBefore: String?, textAfter: String?) -> Bool {
        [textBefore, textAfter].reduce(0) { $0 + ($1 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count }
            < surroundingShortThreshold
    }

    private static let secureRole = "AXSecureTextField"
    private static let skippedRoles: Set<String> = [
        secureRole, "AXMenuBar", "AXMenu", "AXMenuItem", "AXToolbar", "AXScrollBar", "AXSplitter", "AXRuler",
    ]
    private static let textRoles: Set<String> = ["AXStaticText", "AXTextArea", "AXTextField", "AXHeading", "AXLink"]

    /// After this many in a row off screen, the rest of a list is scrolled away too.
    private static let maxOffScreen = 5

    /// Text from around `field`, at most `maxCharacters`, in reading order; nil when there is none. `read` and `text` are
    /// one or two calls to the other app each, and return nil when it has no answer before the deadline.
    public static func collect<Element: Hashable>(
        around field: Element,
        in window: Element,
        deadline: ContinuousClock.Instant,
        parent: (Element) -> Element?,
        read: (Element) -> Node<Element>?,
        text: (Element, _ role: String) -> String?
    ) -> String? {
        var seen: Set<Element> = []
        var before: [String] = [], after: [String] = [] // `before` nearest the field first
        var room = maxCharacters
        var isDone: Bool { room <= 0 || ContinuousClock.now >= deadline }

        func take(_ element: Element, _ role: String, backwards: Bool) {
            guard textRoles.contains(role), !isDone, let found = text(element, role) else { return }
            let chunk = trimmed(found, to: room, keepsEnd: backwards || role == "AXTextArea")
            guard !chunk.isEmpty, !before.contains(chunk), !after.contains(chunk), !ClipboardSecretFilter.looksSensitive(chunk) else { return }
            if backwards { before.append(chunk) } else { after.append(chunk) }
            room -= chunk.count + 3 // " | "
        }
        /// Returns false when `element` is off screen.
        func visit(_ element: Element, backwards: Bool) -> Bool {
            guard seen.insert(element).inserted, let node = read(element) else { return true }
            guard node.isOnScreen else { return false }
            guard let role = node.role, node.subrole != secureRole, !skippedRoles.contains(role) else { return true }
            if !backwards { take(element, role, backwards: false) }
            visit(node.children, backwards: backwards)
            if backwards { take(element, role, backwards: true) }
            return true
        }
        func visit(_ elements: [Element], backwards: Bool) {
            var offScreen: Int? // since the last one on screen; nil until there was one
            for element in backwards ? elements.reversed() : elements {
                if isDone || offScreen == maxOffScreen { return }
                if visit(element, backwards: backwards) { offScreen = 0 } else { offScreen = offScreen.map { $0 + 1 } }
            }
        }

        _ = visit(field, backwards: false)
        var inner = field
        while !isDone, inner != window, let outer = parent(inner) {
            let children = read(outer)?.children ?? []
            let place = children.firstIndex(of: inner) ?? children.endIndex
            visit(Array(children[..<place]), backwards: true)
            visit(Array(children[place...].dropFirst()), backwards: false)
            inner = outer
        }
        let chunks = before.reversed() + after
        return chunks.isEmpty ? nil : chunks.joined(separator: " | ")
    }

    /// `text` on one line in at most `limit` characters, cut between words. `keepsEnd`: a terminal's or a document's
    /// newest text is its last.
    private static func trimmed(_ text: String, to limit: Int, keepsEnd: Bool) -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        var kept: [Substring] = [], length = -1
        for word in keepsEnd ? words.reversed() : words {
            length += word.count + 1
            if length > limit { break }
            kept.append(word)
        }
        return (keepsEnd ? kept.reversed() : kept).joined(separator: " ")
    }
}

// MARK: - Terms the owner ignores

/// The hub's auto-learned terms the owner ignores on this device (an iPhone's app and keyboard share the list). The
/// personal dictionary has nothing to do with it.
public struct AutoDomainTermBlocklist: @unchecked Sendable {
    #if os(iOS)
    public static let shared = AutoDomainTermBlocklist(
        defaults: KeyboardBridge.appGroupIdentifier().flatMap(UserDefaults.init(suiteName:)) ?? .standard
    )
    #else
    public static let shared = AutoDomainTermBlocklist(defaults: .standard)
    #endif

    private static let key = "afterword.training.ignoredTerms"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var terms: [String] { defaults.stringArray(forKey: Self.key) ?? [] }

    public func ignore(_ term: String) {
        defaults.set(terms.filter { $0.caseInsensitiveCompare(term) != .orderedSame } + [term], forKey: Self.key)
    }

    public func restore(_ term: String) {
        defaults.set(terms.filter { $0.caseInsensitiveCompare(term) != .orderedSame }, forKey: Self.key)
    }
}
#endif
