#if os(macOS)
import AfterwordCore
import FluidAudio
import Foundation

/// Optional FluidAudio CTC vocabulary booster (`parakeet-ctc-110m`) for Mac dictation.
///
/// - Separate explicit download stored in `Application Support/Afterword/Models/VocabularyBoost/`
///   (`isExcludedFromBackup = true`). Never downloaded silently on a dictation press.
/// - Uses dictation-calibrated thresholds (`cbw: 0, minSimilarity: 0.7`, per FluidAudio's
///   `VocabularyBoostingSession` doc comment) to avoid false replacements on ordinary prose.
/// - Pre-filters the full vocabulary (personal terms + up to 200 pinned project symbols) in < 1 ms
///   using length-ratio, ASCII letter-bitmask, and byte-level Levenshtein bounds strictly looser
///   than FluidAudio's `0.70` floor (`0.62`), and builds/caches a compact `VocabularyBoostingSession`
///   containing only the surviving non-exact candidate terms. Prose with zero candidates pays < 1 ms
///   instead of scanning a 200+ node BK-tree on every word.
actor MacVocabularyBooster {
    static let approximateModelSizeLabel = "~110 MB"
    static let variant: CtcModelVariant = .ctc110m

    private struct IndexedTerm: Sendable {
        let term: String
        let normalizedCompact: String
        let compactBytes: [UInt8]
        let compactMask: UInt32
        let spokenPhrase: String?
        let spokenBytes: [UInt8]
        let spokenMask: UInt32
    }

    let modelsRootURL: URL
    private let log: AppLog

    private var loadedModels: CtcModels?
    private var cachedTokenizer: CtcTokenizer?
    private var tokenIdCache: [String: [Int]] = [:]
    private var indexedVocabulary: (terms: [String], entries: [IndexedTerm])?
    private var subsetSessions: [String: VocabularyBoostingSession] = [:]
    private var subsetSessionOrder: [String] = []
    private var isDownloading = false
    private var isLoading = false

    private static let maxCachedSubsetSessions = 24
    private static let prefilterMinSimilarity: Float = 0.68

    init(modelsRootURL: URL, log: AppLog) {
        self.modelsRootURL = modelsRootURL
        self.log = log
        // Silence FluidAudio debug logs (they print raw transcript words & slow rescoring by >300 ms in Debug).
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
        try? FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excludedURL = modelsRootURL
        try? excludedURL.setResourceValues(values)
    }

    /// Canonical folder named `<variant.repo.folderName>` inside `modelsRootURL` so `CtcModels.download`,
    /// `CtcModels.load`, and `CtcModels.modelsExist` all resolve to the exact same directory.
    nonisolated var modelDirectory: URL {
        modelsRootURL.appendingPathComponent(Self.variant.repo.folderName, isDirectory: true)
    }

    nonisolated func isInstalled() -> Bool {
        CtcModels.modelsExist(at: modelDirectory)
    }

    func downloadModel(progressHandler: @escaping @Sendable (Double) -> Void) async throws {
        guard !isDownloading else { return }
        isDownloading = true
        defer { isDownloading = false }

        try FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excludedURL = modelsRootURL
        try? excludedURL.setResourceValues(values)

        if isInstalled() {
            progressHandler(1.0)
            return
        }
        log.info("Downloading Parakeet CTC vocabulary boosting model into \(modelDirectory.lastPathComponent)")
        _ = try await CtcModels.download(
            to: modelDirectory,
            variant: Self.variant,
            force: false,
            progressHandler: { progress in
                let fraction = min(max(progress.fractionCompleted.isFinite ? progress.fractionCompleted : 0, 0), 0.99)
                progressHandler(fraction)
            }
        )
        progressHandler(1.0)
        log.info("Downloaded Parakeet CTC vocabulary boosting model")
    }

    func removeModel() async throws {
        guard !isDownloading, !isLoading else {
            throw TranscriptionError.failed(reason: "Vocabulary boosting model is currently busy.")
        }
        unload()
        let dir = modelDirectory
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
            log.info("Removed Parakeet CTC vocabulary boosting model")
        }
    }

    func unload() {
        subsetSessions.removeAll()
        subsetSessionOrder.removeAll()
        tokenIdCache.removeAll()
        cachedTokenizer = nil
        loadedModels = nil
    }

    /// Preloads the CTC model, tokenizer, and fast vocabulary index for `terms` when installed.
    func warmUp(terms: [String]) async {
        let normalized = Self.normalizeTerms(terms)
        guard !normalized.isEmpty, isInstalled() else { return }
        _ = index(for: normalized)
        do {
            let models = try await ensureLoadedModels()
            let tokenizer = try await ensureTokenizer(for: models)
            for term in normalized where tokenIdCache[term] == nil {
                tokenIdCache[term] = tokenizer.encode(term)
            }
        } catch {
            log.warning("Vocabulary boosting warm-up failed: \(error.localizedDescription)")
        }
    }

    /// Rescores a decoded dictation clip against CTC acoustic evidence when `terms` is non-empty,
    /// the CTC model is installed, and at least one non-exact transcript span is a plausible
    /// acoustic candidate. Always falls back cleanly to `text` on any error — boosting never
    /// breaks dictation.
    func rescoreIfApplicable(
        text: String,
        tokenTimings: [TokenTiming],
        audioSamples: [Float],
        terms: [String]
    ) async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !tokenTimings.isEmpty, !audioSamples.isEmpty else { return trimmed }
        let normalized = Self.normalizeTerms(terms)
        guard !normalized.isEmpty, isInstalled() else { return trimmed }

        let entries = index(for: normalized)
        let candidateTerms = Self.candidateTerms(for: trimmed, in: entries)
        guard !candidateTerms.isEmpty else { return trimmed }

        do {
            let boostingSession = try await session(forCandidateTerms: candidateTerms)
            guard boostingSession.hasCTCRescoringCandidates(text: trimmed, tokenTimings: tokenTimings) else {
                return trimmed
            }
            if let output = await boostingSession.rescore(
                text: trimmed,
                tokenTimings: tokenTimings,
                audioSamples: audioSamples
            ), output.wasModified {
                let rescored = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !rescored.isEmpty {
                    return rescored
                }
            }
        } catch {
            log.warning("Vocabulary boosting skipped: \(error.localizedDescription)")
        }
        return trimmed
    }

    // MARK: - Fast Candidate Pre-Filter

    private func index(for normalizedTerms: [String]) -> [IndexedTerm] {
        if let existing = indexedVocabulary, existing.terms == normalizedTerms {
            return existing.entries
        }
        let built = normalizedTerms.compactMap { term -> IndexedTerm? in
            let compact = Self.normalizeCompact(term)
            guard compact.count >= 2 else { return nil }
            let compactBytes = Array(compact.utf8)
            let spoken = ProjectVocabularyScanner.spokenWords(of: term)?.joined(separator: " ")
            let spokenBytes = spoken.map { Array($0.utf8) } ?? []
            return IndexedTerm(
                term: term,
                normalizedCompact: compact,
                compactBytes: compactBytes,
                compactMask: Self.asciiMask(compactBytes),
                spokenPhrase: spoken,
                spokenBytes: spokenBytes,
                spokenMask: Self.asciiMask(spokenBytes)
            )
        }
        indexedVocabulary = (normalizedTerms, built)
        return built
    }

    /// Returns vocabulary terms that have at least one non-exact transcript span (1-, 2-, or 3-word)
    /// above `prefilterMinSimilarity`. Terms that already appear verbatim (case-insensitively) are
    /// handled deterministically in < 1 ms by `DictationVocabulary.restoringTermSpellings`, so we
    /// skip CTC inference when nothing in the clip actually needs acoustic disambiguation.
    private static func candidateTerms(for text: String, in entries: [IndexedTerm]) -> [String] {
        // Keep internal hyphens/dots intact (e.g. "apply-f", "main.swift") so code flags and
        // filenames are never split and rejoined into unrelated short symbols like "AppLog".
        let rawTokens = text.lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: CharacterSet.alphanumerics.inverted) }
            .filter { !$0.isEmpty }
        guard !rawTokens.isEmpty else { return [] }

        struct Span {
            let text: String
            let bytes: [UInt8]
            let mask: UInt32
            let isPhrase: Bool
        }

        var spans: [Span] = []
        spans.reserveCapacity(rawTokens.count * 4)
        var exactCompactSpans = Set<String>()
        var exactPhraseSpans = Set<String>()

        let isPlainWord: (String) -> Bool = { token in
            token.allSatisfy { $0.isLetter || $0.isNumber }
        }

        for i in 0..<rawTokens.count {
            let w1 = rawTokens[i]
            exactCompactSpans.insert(w1)
            let w1Plain = isPlainWord(w1)
            if w1Plain {
                let b1 = Array(w1.utf8)
                spans.append(Span(text: w1, bytes: b1, mask: asciiMask(b1), isPhrase: false))
            }

            if w1Plain, i + 1 < rawTokens.count {
                let w2 = rawTokens[i + 1]
                if isPlainWord(w2), w2.count >= 2 {
                    let c2 = w1 + w2
                    exactCompactSpans.insert(c2)
                    let bc2 = Array(c2.utf8)
                    spans.append(Span(text: c2, bytes: bc2, mask: asciiMask(bc2), isPhrase: false))

                    let p2 = w1 + " " + w2
                    exactPhraseSpans.insert(p2)
                    let bp2 = Array(p2.utf8)
                    spans.append(Span(text: p2, bytes: bp2, mask: asciiMask(bp2), isPhrase: true))
                }
            }
            if w1Plain, i + 2 < rawTokens.count {
                let w2 = rawTokens[i + 1]
                let w3 = rawTokens[i + 2]
                if isPlainWord(w2), isPlainWord(w3), w2.count >= 2, w3.count >= 2 {
                    let c3 = w1 + w2 + w3
                    exactCompactSpans.insert(c3)
                    if c3.count >= 6 {
                        let bc3 = Array(c3.utf8)
                        spans.append(Span(text: c3, bytes: bc3, mask: asciiMask(bc3), isPhrase: false))
                    }
                    let p3 = w1 + " " + w2 + " " + w3
                    exactPhraseSpans.insert(p3)
                    let bp3 = Array(p3.utf8)
                    spans.append(Span(text: p3, bytes: bp3, mask: asciiMask(bp3), isPhrase: true))
                }
            }
        }

        var matched: [String] = []
        for entry in entries {
            // Skip terms already transcribed verbatim (or as exact spaced multi-part words);
            // `DictationVocabulary.restoringTermSpellings` restores their exact spelling in < 1 ms.
            if exactCompactSpans.contains(entry.normalizedCompact) { continue }
            if let spoken = entry.spokenPhrase, exactPhraseSpans.contains(spoken) { continue }

            var hit = false
            for span in spans {
                if !span.isPhrase {
                    if similarityAtLeast(
                        span.bytes, span.mask,
                        entry.compactBytes, entry.compactMask,
                        threshold: prefilterMinSimilarity
                    ) {
                        hit = true
                        break
                    }
                } else if !entry.spokenBytes.isEmpty {
                    if similarityAtLeast(
                        span.bytes, span.mask,
                        entry.spokenBytes, entry.spokenMask,
                        threshold: prefilterMinSimilarity
                    ) {
                        hit = true
                        break
                    }
                }
            }
            if hit {
                matched.append(entry.term)
                if matched.count >= 16 { break }
            }
        }
        return matched
    }

    private static func normalizeCompact(_ raw: String) -> String {
        String(raw.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    private static func asciiMask(_ bytes: [UInt8]) -> UInt32 {
        var mask: UInt32 = 0
        for b in bytes {
            if b >= 97 && b <= 122 {
                mask |= 1 &<< UInt32(b - 97)
            } else if b >= 48 && b <= 57 {
                mask |= 1 &<< 26
            }
        }
        return mask
    }

    /// Exact lower-bounded similarity check (`1 - editDistance / maxLen >= threshold`).
    private static func similarityAtLeast(
        _ a: [UInt8], _ maskA: UInt32,
        _ b: [UInt8], _ maskB: UInt32,
        threshold: Float
    ) -> Bool {
        let m = a.count
        let n = b.count
        let maxLen = max(m, n)
        guard maxLen >= 3 else { return false }
        let maxDist = Int(floor((1.0 - threshold) * Float(maxLen)))
        if abs(m - n) > maxDist { return false }
        // Every character class present in one string but absent in the other costs at least 1 edit
        // (lower bound: max of one-sided unique-letter mismatches).
        let uniqueInAOnly = (maskA & ~maskB).nonzeroBitCount
        let uniqueInBOnly = (maskB & ~maskA).nonzeroBitCount
        if max(uniqueInAOnly, uniqueInBOnly) > maxDist { return false }

        // Banded 1D Levenshtein with early abort when row minimum exceeds `maxDist`.
        var prev = [Int](repeating: 0, count: n + 1)
        var curr = [Int](repeating: 0, count: n + 1)
        for j in 0...n { prev[j] = j }
        for i in 1...m {
            curr[0] = i
            var rowMin = i
            let ai = a[i - 1]
            for j in 1...n {
                let cost = (ai == b[j - 1]) ? 0 : 1
                let del = prev[j] + 1
                let ins = curr[j - 1] + 1
                let sub = prev[j - 1] + cost
                let val = min(min(del, ins), sub)
                curr[j] = val
                if val < rowMin { rowMin = val }
            }
            if rowMin > maxDist { return false }
            swap(&prev, &curr)
        }
        let dist = prev[n]
        let sim = 1.0 - (Float(dist) / Float(maxLen))
        return sim >= threshold
    }

    // MARK: - Compact Subset Session Cache

    private func session(forCandidateTerms candidateTerms: [String]) async throws -> VocabularyBoostingSession {
        let key = candidateTerms.joined(separator: "\u{1F}")
        if let existing = subsetSessions[key] {
            return existing
        }
        let models = try await ensureLoadedModels()
        let tokenizer = try await ensureTokenizer(for: models)
        let vocabTerms: [CustomVocabularyTerm] = candidateTerms.compactMap { term in
            let ids: [Int]
            if let cached = tokenIdCache[term] {
                ids = cached
            } else {
                ids = tokenizer.encode(term)
                tokenIdCache[term] = ids
            }
            guard !ids.isEmpty else { return nil }
            return CustomVocabularyTerm(text: term, ctcTokenIds: ids)
        }
        let context = CustomVocabularyContext(terms: vocabTerms)
        // Dictation-calibrated thresholds: cbw 0, minSimilarity 0.7 (fewer wrong replacements on prose).
        let thresholds = VocabularyBoostingSession.Thresholds(cbw: 0, minSimilarity: 0.7)
        let built = try await VocabularyBoostingSession(
            vocabulary: context,
            ctcModels: models,
            thresholds: thresholds
        )
        subsetSessions[key] = built
        subsetSessionOrder.append(key)
        if subsetSessionOrder.count > Self.maxCachedSubsetSessions {
            let evicted = subsetSessionOrder.removeFirst()
            subsetSessions.removeValue(forKey: evicted)
        }
        return built
    }

    private func ensureLoadedModels() async throws -> CtcModels {
        if let loadedModels { return loadedModels }
        guard isInstalled() else {
            throw TranscriptionError.engineUnavailable(reason: "Vocabulary boosting CTC model is not installed.")
        }
        isLoading = true
        defer { isLoading = false }
        let start = ContinuousClock.now
        let models = try await CtcModels.loadDirect(from: modelDirectory, variant: Self.variant)
        loadedModels = models
        let elapsed = MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
        log.info("Loaded Parakeet CTC vocabulary boosting model in \(elapsed) ms")
        return models
    }

    private func ensureTokenizer(for models: CtcModels) async throws -> CtcTokenizer {
        if let cachedTokenizer { return cachedTokenizer }
        let dir = models.directory ?? modelDirectory
        let tokenizer = try await CtcTokenizer.load(from: dir)
        cachedTokenizer = tokenizer
        return tokenizer
    }

    private static func normalizeTerms(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for term in raw {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}
#endif
