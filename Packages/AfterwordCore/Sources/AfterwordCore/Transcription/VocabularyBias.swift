import Foundation

/// Cohere's tokenizer, from the pieces in the model folder's `vocab.json`: BPE whose merges are in the order of the
/// ids. It gives the ids of the model's own tokenizer (3,172 words and terms compared, none different).
public struct CoherePieceTokenizer: Sendable {
    static let space: Character = "\u{2581}"

    let pieces: [String]
    private let ids: [String: Int]

    public init(pieces: [String]) {
        self.pieces = pieces
        ids = Dictionary(pieces.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Nil when a character has neither a piece nor a byte piece.
    func encode(_ text: String) -> [Int]? {
        var parts = text.unicodeScalars.map { $0 == " " ? String(Self.space) : String($0) }
        while true {
            var best: (id: Int, index: Int)?
            for index in parts.indices.dropLast() {
                if let id = ids[parts[index] + parts[index + 1]], best.map({ id < $0.id }) ?? true { best = (id, index) }
            }
            guard let best else { break }
            parts[best.index] += parts.remove(at: best.index + 1)
        }
        var tokens: [Int] = []
        for part in parts {
            if let id = ids[part] {
                tokens.append(id)
            } else {
                for byte in part.utf8 {
                    guard let id = ids[String(format: "<0x%02X>", byte)] else { return nil }
                    tokens.append(id)
                }
            }
        }
        return tokens
    }
}

/// The words a decoder leans towards, as a prefix trie of their tokens. Immutable, so any thread may share it.
///
/// Every token along a term adds one weight to a hypothesis's score. The weight is only lent until the term is complete
/// and its word over; a hypothesis that leaves the branch before that gives it back (failure backoff). Where the tokens
/// already read end in the beginning of another term, it goes on from there and keeps what that term has lent.
public struct VocabularyBiasTrie: Sendable {
    public static let defaultWeight: Float = 2.5
    /// From 5 on, terms are worth repeating forever (CBT-189).
    public static let maximumWeight: Float = 3
    /// `State.pending` has a bit per token of a term.
    static let maximumTermTokens = 64
    /// Rejects prose hints in O(1) before quadratic BPE merge tokenization.
    static let maximumTermBytes = 256

    /// `weight` as it may be used; 0 turns biasing off.
    public static func clampedWeight(_ weight: Float) -> Float {
        weight > 0 ? min(weight, maximumWeight) : 0
    }

    struct Node: Sendable {
        var children: [Int: Int] = [:]
        /// The node of the longest other term beginning that the tokens up to here end in; the root when there is none.
        var fallback = 0
        var depth = 0
        /// Tokens in the longest term that ends here; 0 when none does.
        var completes = 0
    }

    /// How far into the trie one hypothesis is, and what it has been lent and has earned.
    public struct State: Sendable, Equatable {
        var node = 0
        /// Bit i: the token i back carries a weight that is only lent.
        var pending: UInt64 = 0
        /// Tokens of a term that is complete if its word ends here.
        var completes = 0
        /// Weights of a term followed by a plural `s`, earned only if the word ends at the next token or EOS.
        var pluralPending = 0
        var isInsideWord = false
        /// Tokens of finished terms: theirs to keep.
        public internal(set) var earned = 0

        /// The weights in the hypothesis's score now.
        public var weights: Int { earned + max(pending.nonzeroBitCount, pluralPending) }

        mutating func earn() {
            let term = VocabularyBiasTrie.lowBits(completes)
            earned += (pending & term).nonzeroBitCount
            pending &= ~term
            completes = 0
        }
    }

    private(set) var nodes = [Node()]
    /// By token: whether it goes on with a word begun before it, and whether the next one could go on with its own.
    private let continuesWord, endsInsideWord: [Bool]
    /// Letters a term's word may still take: "workstream" is also said "workstreams".
    private let plural: Int?

    public var isEmpty: Bool { nodes.count == 1 }
    /// The tokens a term can begin with.
    var firstTokens: Dictionary<Int, Int>.Keys { nodes[0].children.keys }

    public init(terms: [String], tokenizer: CoherePieceTokenizer) {
        func isWordCharacter(_ character: Character?) -> Bool { character.map { $0.isLetter || $0.isNumber } ?? false }
        /// Bytes are parts of characters that have no piece: "@" is one.
        func isByte(_ piece: String) -> Bool { piece.utf8.count == 6 && piece.hasPrefix("<0x") }
        continuesWord = tokenizer.pieces.map { !isByte($0) && isWordCharacter($0.first) }
        endsInsideWord = tokenizer.pieces.map { !isByte($0) && isWordCharacter($0.last) }
        plural = tokenizer.pieces.firstIndex(of: "s")

        var paths: [[Int]] = [[]]
        for term in terms where Self.isUseful(term) {
            for spelling in Self.spellings(of: term) {
                // At the start of a word, and right after an opening quote, a hyphen or a slash.
                for text in [" " + spelling, spelling] {
                    guard let tokens = tokenizer.encode(text), tokens.count <= Self.maximumTermTokens else { continue }
                    var node = 0
                    for token in tokens {
                        if let next = nodes[node].children[token] {
                            node = next
                        } else {
                            nodes.append(Node(depth: nodes[node].depth + 1))
                            paths.append(paths[node] + [token])
                            nodes[node].children[token] = nodes.count - 1
                            node = nodes.count - 1
                        }
                    }
                    nodes[node].completes = nodes[node].depth
                }
            }
        }

        // Shorter paths first: a fallback is always shorter than its node, and may complete a term of its own.
        for node in nodes.indices.dropFirst().sorted(by: { nodes[$0].depth < nodes[$1].depth }) {
            let path = paths[node]
            for start in path.indices.dropFirst() where !(continuesWord[path[start]] && endsInsideWord[path[start - 1]]) {
                if let found = self.node(at: path[start...]) {
                    nodes[node].fallback = found
                    if nodes[node].completes == 0 { nodes[node].completes = nodes[found].completes }
                    break
                }
            }
        }
    }

    private func node(at path: ArraySlice<Int>) -> Int? {
        var node = 0
        for token in path {
            guard let next = nodes[node].children[token] else { return nil }
            node = next
        }
        return node
    }

    // MARK: Which terms, spelled how

    /// Words so common that leaning towards them could only do harm.
    private static let stopwords: Set<String> = [
        "a", "about", "after", "again", "all", "also", "am", "an", "and", "any", "are", "as", "at", "back", "be", "because",
        "been", "before", "being", "but", "by", "can", "could", "did", "do", "does", "doing", "done", "down", "each", "even",
        "every", "few", "first", "for", "from", "get", "give", "go", "going", "good", "got", "had", "has", "have", "he", "her",
        "here", "him", "his", "how", "i", "if", "in", "into", "is", "it", "its", "just", "know", "last", "let", "like", "look",
        "made", "make", "many", "may", "me", "more", "most", "much", "must", "my", "need", "new", "next", "no", "not", "now",
        "of", "off", "ok", "okay", "on", "one", "only", "or", "other", "our", "out", "over", "own", "people", "really", "right",
        "said", "same", "say", "see", "she", "should", "so", "some", "still", "such", "take", "than", "that", "the", "their",
        "them", "then", "there", "these", "they", "thing", "think", "this", "those", "time", "to", "too", "two", "under", "up",
        "us", "use", "very", "want", "was", "way", "we", "well", "were", "what", "when", "where", "which", "while", "who",
        "why", "will", "with", "work", "would", "yeah", "yes", "yet", "you", "your",
    ]

    /// Not a stopword or a phrase of nothing else, within the byte cap, and of one or two characters only an acronym ("T3").
    static func isUseful(_ term: String) -> Bool {
        guard term.utf8.count <= maximumTermBytes else { return false }
        let words = term.split { !$0.isLetter && !$0.isNumber && $0 != "'" }
        guard words.contains(where: { !stopwords.contains($0.lowercased()) }) else { return false }
        return words.reduce(0) { $0 + $1.count } > 2 || isAcronym(term)
    }

    private static func isAcronym(_ term: String) -> Bool {
        term.contains(where: \.isUppercase) && !term.contains(where: \.isLowercase)
    }

    /// As it is written, in lowercase, and for a lowercase term as a name or the first word of a sentence. A term of three
    /// letters only as it is written: "git" is too near "get", and "elo" to "hello".
    static func spellings(of term: String) -> [String] {
        let term = term.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let lowercase = term.lowercased()
        guard term.count > 3 else { return [term] }
        return term == lowercase ? [term, term.capitalized] : [term, lowercase]
    }

    // MARK: Reading a hypothesis

    private static func lowBits(_ count: Int) -> UInt64 { count >= 64 ? .max : (1 << UInt64(count)) - 1 }

    /// The tokens that would go on with a term from `state`.
    func continuations(of state: State) -> [Int] {
        var tokens: [Int] = []
        var node = state.node
        while node != 0 {
            tokens += nodes[node].children.keys
            node = nodes[node].fallback
        }
        return tokens
    }

    func advance(_ state: State, by token: Int) -> State {
        var next = state
        let isSameWord = continuesWord[token] && state.isInsideWord
        var deferredPlural = 0
        if !isSameWord {
            if next.completes > 0 {
                next.earn()
            } else if next.pluralPending > 0 {
                next.earned += next.pluralPending
            }
        } else if next.completes > 0, token == plural {
            deferredPlural = (next.pending & Self.lowBits(next.completes)).nonzeroBitCount
        }
        next.completes = 0
        next.pluralPending = deferredPlural
        next.isInsideWord = endsInsideWord[token]

        var node = state.node
        var child = nodes[node].children[token]
        while child == nil, node != 0 {
            node = nodes[node].fallback
            child = nodes[node].children[token]
        }
        guard let child, node != 0 || !isSameWord else {
            next.node = 0
            next.pending = 0
            return next
        }
        next.node = child
        next.pending = (next.pending << 1 | 1) & Self.lowBits(nodes[child].depth)
        next.completes = nodes[child].completes
        return next
    }

    /// The end of the text: a complete term is earned, and the rest is given back.
    func finish(_ state: State) -> State {
        var last = state
        if last.completes > 0 {
            last.earn()
        } else if last.pluralPending > 0 {
            last.earned += last.pluralPending
        }
        last.pluralPending = 0
        last.pending = 0
        last.node = 0
        return last
    }
}
