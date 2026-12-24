import Foundation

/// Scans pinned project folders in a bounded, `.gitignore`-aware pass and extracts multi-part
/// code identifiers (file stems and top-level type/function declarations) for dictation vocabulary
/// biasing and spelling restoration.
///
/// Design guardrails (docs/MAC_DICTATION.md Phase 2):
/// - Has its own symbol budget (`maxSymbols = 200`), separate from `DictationVocabulary.maxHints` (100).
/// - Only multi-part identifiers (`CamelCase`, `PascalCase`, `snake_case`, `kebab-case`) apply
///   automatically, so common English single words (`User`, `Store`, `View`, `Data`) never trigger
///   false replacements on ordinary prose.
/// - Respects `.gitignore` rules plus built-in build/cache exclusions, bounded file counts, and
///   bounded file sizes so even large repositories scan in tens of milliseconds.
public enum ProjectVocabularyScanner {
    public static let maxSymbols = 200
    public static let maxFilesPerFolder = 2_000
    public static let maxFileBytes = 256 * 1024

    public struct ScanResult: Equatable, Sendable {
        public var symbols: [String]
        public var scannedFiles: Int
        public var foldersScanned: Int

        public init(symbols: [String] = [], scannedFiles: Int = 0, foldersScanned: Int = 0) {
            self.symbols = symbols
            self.scannedFiles = scannedFiles
            self.foldersScanned = foldersScanned
        }
    }

    private static let skippedDirectoryNames: Set<String> = [
        ".git", ".hg", ".svn", ".build", ".swiftpm", "DerivedData", "node_modules", ".venv", "venv",
        "__pycache__", "target", "dist", "build", ".next", ".nuxt", ".cache", "Pods", "Carthage",
        ".gradle", ".idea", ".xcode", "vendor",
    ]

    private static let skippedExtensions: Set<String> = [
        "xcassets", "mlmodelc", "mlpackage", "framework", "xcframework", "app", "appex", "bundle",
        "png", "jpg", "jpeg", "gif", "webp", "ico", "icns", "pdf", "wav", "aac", "m4a", "mp3", "mp4", "mov",
        "zip", "tar", "gz", "sqlite", "db", "bin", "o", "a", "dylib",
    ]

    private static let sourceCodeExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go", "kt", "kts", "java", "rb", "c", "h", "cpp", "hpp",
    ]

    /// Words a declared name follows, and what one is worth.
    private static let declarationWeights: [[UInt8]: Int] = Dictionary(uniqueKeysWithValues: [
        "struct", "enum", "actor", "protocol", "interface", "typealias", "type", "trait", "record",
        "def", "func", "fn", "function",
    ].map { (Array($0.utf8), 4) } + [(Array("class".utf8), 8)])

    /// The names `source` declares ("struct Name", "def name", "func name"), 4 to 61 characters long.
    private static func declarations(in source: Data, found: (String, Int) -> Void) {
        source.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            func isWord(_ byte: UInt8) -> Bool {
                (97...122).contains(byte) || (65...90).contains(byte) || (48...57).contains(byte) || byte == 95
            }
            func isSpace(_ byte: UInt8) -> Bool { byte == 32 || (9...13).contains(byte) }
            var at = 0
            while at < bytes.count {
                guard isWord(bytes[at]) else { at += 1; continue }
                let start = at
                while at < bytes.count, isWord(bytes[at]) { at += 1 }
                guard (2...9).contains(at - start), start == 0 || isSpace(bytes[start - 1]), at < bytes.count, isSpace(bytes[at]),
                      let weight = declarationWeights[Array(bytes[start..<at])] else { continue }
                var name = at
                while name < bytes.count, isSpace(bytes[name]) { name += 1 }
                var end = name
                while end < bytes.count, isWord(bytes[end]) { end += 1 }
                guard (4...61).contains(end - name), !(48...57).contains(bytes[name]) else { continue }
                found(String(decoding: bytes[name..<end], as: UTF8.self), weight)
            }
        }
    }

    /// Scans all valid folder paths and returns a deduplicated, bounded list of multi-part symbols.
    public static func scan(
        folderPaths: [String],
        maxSymbols: Int = Self.maxSymbols,
        maxFilesPerFolder: Int = Self.maxFilesPerFolder
    ) -> ScanResult {
        guard maxSymbols > 0 else { return ScanResult() }
        var fileStemScores: [String: (canonical: String, score: Int)] = [:]
        var scannedFiles = 0
        var foldersScanned = 0

        for rawPath in folderPaths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            let rootURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            foldersScanned += 1
            scannedFiles += scanFolder(
                rootURL: rootURL,
                maxFiles: maxFilesPerFolder,
                scores: &fileStemScores
            )
        }

        let ordered = fileStemScores.values
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.canonical.localizedStandardCompare(rhs.canonical) == .orderedAscending
            }
            .prefix(maxSymbols)
            .map(\.canonical)

        return ScanResult(symbols: Array(ordered), scannedFiles: scannedFiles, foldersScanned: foldersScanned)
    }

    /// True only for multi-part code identifiers (`CamelCase`, `PascalCase`, `snake_case`, `kebab-case`)
    /// so ordinary English single words never apply automatically.
    public static func isMultiPartIdentifier(_ raw: String) -> Bool {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.count >= 5, token.count <= 64 else { return false }
        guard token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            return false
        }
        guard token.contains(where: \.isLetter) else { return false }

        // snake_case or kebab-case with at least 2 alphabetic parts of length >= 2
        if token.contains("_") || token.contains("-") {
            let parts = token.split(whereSeparator: { $0 == "_" || $0 == "-" })
            let meaningful = parts.filter { $0.count >= 2 && $0.contains(where: \.isLetter) }
            return meaningful.count >= 2
        }

        // CamelCase / PascalCase: look for lower->upper transitions (e.g. `dictationPipeline`, `AfterwordCore`)
        // or acronym->word transitions (e.g. `HTTPClient`, `URLSession`, `CKRecord`).
        let chars = Array(token)
        var transitions = 0
        for idx in 1..<chars.count {
            let prev = chars[idx - 1]
            let curr = chars[idx]
            if prev.isLowercase && curr.isUppercase {
                transitions += 1
            } else if idx + 1 < chars.count, prev.isUppercase, curr.isUppercase, chars[idx + 1].isLowercase {
                transitions += 1
            }
        }
        return transitions >= 1
    }

    /// Splits a multi-part identifier (`DictationPipeline`, `CloudSyncEngine`, `max_retry_count`,
    /// `HTTPClient`) into its lowercase spoken words (`["dictation", "pipeline"]`, etc.), or `nil`
    /// if it does not split into at least two meaningful words.
    public static func spokenWords(of identifier: String) -> [String]? {
        guard isMultiPartIdentifier(identifier) else { return nil }
        let rawSegments = identifier.split(whereSeparator: { $0 == "_" || $0 == "-" })
        var words: [String] = []
        for segment in rawSegments {
            let chars = Array(segment)
            guard !chars.isEmpty else { continue }
            var start = 0
            for idx in 1..<chars.count {
                let prev = chars[idx - 1]
                let curr = chars[idx]
                let nextIsLower = (idx + 1 < chars.count) && chars[idx + 1].isLowercase
                if (prev.isLowercase && curr.isUppercase)
                    || (prev.isUppercase && curr.isUppercase && nextIsLower)
                    || (prev.isNumber && curr.isLetter) {
                    let piece = String(chars[start..<idx]).lowercased()
                    if !piece.isEmpty { words.append(piece) }
                    start = idx
                }
            }
            let tail = String(chars[start..<chars.count]).lowercased()
            if !tail.isEmpty { words.append(tail) }
        }
        guard words.count >= 2 else { return nil }
        let letterCount = words.reduce(0) { $0 + $1.filter(\.isLetter).count }
        guard letterCount >= 7 else { return nil }
        return words
    }

    // MARK: - Folder traversal

    private static func scanFolder(
        rootURL: URL,
        maxFiles: Int,
        scores: inout [String: (canonical: String, score: Int)]
    ) -> Int {
        let fm = FileManager.default
        var filesVisited = 0
        // Folders full of data files don't use up `maxFiles`, but still end the walk.
        var itemsLeft = maxFiles * 25

        func record(_ symbol: String, weight: Int) {
            guard isMultiPartIdentifier(symbol) else { return }
            let key = symbol.lowercased()
            if var existing = scores[key] {
                existing.score += weight
                // Prefer mixed-case canonical spelling over all-lowercase.
                if existing.canonical == existing.canonical.lowercased(), symbol != symbol.lowercased() {
                    existing.canonical = symbol
                }
                scores[key] = existing
            } else {
                scores[key] = (symbol, weight)
            }
        }

        func walk(directory: URL, relativePrefix: String, inheritedRules: [GitIgnoreRule]) {
            guard filesVisited < maxFiles else { return }
            let localRules = inheritedRules + loadGitIgnore(in: directory, basePrefix: relativePrefix)

            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .isRegularFileKey]
            guard let items = try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            ) else { return }

            let sorted = items.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for item in sorted {
                guard filesVisited < maxFiles, itemsLeft > 0 else { return }
                itemsLeft -= 1
                let name = item.lastPathComponent
                let relPath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
                guard let values = try? item.resourceValues(forKeys: keys) else { continue }
                if values.isSymbolicLink == true { continue }

                let isDir = values.isDirectory == true
                let ext = item.pathExtension.lowercased()
                if skippedExtensions.contains(ext) { continue }
                if isDir && skippedDirectoryNames.contains(name) { continue }
                if isIgnored(relativePath: relPath, name: name, isDirectory: isDir, rules: localRules) {
                    continue
                }

                if isDir {
                    walk(directory: item, relativePrefix: relPath, inheritedRules: localRules)
                } else if values.isRegularFile == true, sourceCodeExtensions.contains(ext) {
                    filesVisited += 1
                    let stem = item.deletingPathExtension().lastPathComponent
                    record(stem, weight: 10)

                    guard let size = values.fileSize,
                          size > 0, size <= maxFileBytes,
                          let source = try? Data(contentsOf: item, options: .mappedIfSafe) else {
                        continue
                    }
                    declarations(in: source) { record($0, weight: $1) }
                }
            }
        }

        walk(directory: rootURL, relativePrefix: "", inheritedRules: [])
        return filesVisited
    }

    // MARK: - Lightweight .gitignore matcher

    private struct GitIgnoreRule {
        let basePrefix: String
        let pattern: String
        let isNegated: Bool
        let directoryOnly: Bool
        let hasSlash: Bool
        let regex: NSRegularExpression
    }

    private static func loadGitIgnore(in directory: URL, basePrefix: String) -> [GitIgnoreRule] {
        let ignoreURL = directory.appendingPathComponent(".gitignore", isDirectory: false)
        guard let text = try? String(contentsOf: ignoreURL, encoding: .utf8) else { return [] }
        var rules: [GitIgnoreRule] = []
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            var negated = false
            if line.hasPrefix("!") {
                negated = true
                line.removeFirst()
            }
            var dirOnly = false
            if line.hasSuffix("/") {
                dirOnly = true
                line.removeLast()
            }
            let anchored = line.hasPrefix("/")
            if anchored { line.removeFirst() }
            guard !line.isEmpty else { continue }
            let hasSlash = anchored || line.contains("/")
            guard let regex = compileGlobRegex(line, matchFullPath: hasSlash) else { continue }
            rules.append(GitIgnoreRule(
                basePrefix: basePrefix,
                pattern: line,
                isNegated: negated,
                directoryOnly: dirOnly,
                hasSlash: hasSlash,
                regex: regex
            ))
        }
        return rules
    }

    private static func isIgnored(
        relativePath: String,
        name: String,
        isDirectory: Bool,
        rules: [GitIgnoreRule]
    ) -> Bool {
        var ignored = false
        for rule in rules {
            if rule.directoryOnly && !isDirectory { continue }
            let scopedPath: String
            if rule.basePrefix.isEmpty {
                scopedPath = relativePath
            } else if relativePath.hasPrefix(rule.basePrefix + "/") {
                scopedPath = String(relativePath.dropFirst(rule.basePrefix.count + 1))
            } else {
                continue
            }
            let target = rule.hasSlash ? scopedPath : name
            let range = NSRange(location: 0, length: (target as NSString).length)
            if rule.regex.firstMatch(in: target, range: range) != nil {
                ignored = !rule.isNegated
            }
        }
        return ignored
    }

    private static func compileGlobRegex(_ glob: String, matchFullPath: Bool) -> NSRegularExpression? {
        var pattern = "^"
        let chars = Array(glob)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "*" {
                if i + 1 < chars.count && chars[i + 1] == "*" {
                    if i + 2 < chars.count && chars[i + 2] == "/" {
                        pattern += "(?:.*/)?"
                        i += 3
                        continue
                    }
                    pattern += ".*"
                    i += 2
                    continue
                }
                pattern += matchFullPath ? "[^/]*" : ".*"
            } else if ch == "?" {
                pattern += matchFullPath ? "[^/]" : "."
            } else {
                pattern += NSRegularExpression.escapedPattern(for: String(ch))
            }
            i += 1
        }
        pattern += "$"
        return try? NSRegularExpression(pattern: pattern)
    }
}
