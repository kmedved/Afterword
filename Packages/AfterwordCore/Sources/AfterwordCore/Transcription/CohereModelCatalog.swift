import Foundation

/// Runtime backend executing a Cohere Transcribe model on Mac.
public enum CohereRuntimeBackend: String, Codable, Sendable, Equatable, Hashable {
    /// Native Swift + Metal 4 GPU kernels (macOS 26+ Apple Silicon; INT8 encoder, 4-bit GPU decoder).
    case metal4
    /// FluidVoice-Labs 8-bit Core ML export (fallback for older macOS or existing Core ML installs).
    case coreML

    public var displayName: String {
        switch self {
        case .metal4: "Metal 4 GPU"
        case .coreML: "Core ML"
        }
    }
}

/// Curated Cohere Transcribe 2 / 2.0 Nano model preset (`Apache License 2.0`).
public struct CohereModelPreset: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let shortName: String
    public let approximateSize: String
    public let metalApproximateSize: String
    public let repoID: String
    public let hfRepoID: String
    public let folderName: String
    public let isNano: Bool
    public let summary: String

    public init(
        id: String,
        displayName: String,
        shortName: String,
        approximateSize: String,
        metalApproximateSize: String? = nil,
        repoID: String,
        hfRepoID: String? = nil,
        folderName: String,
        isNano: Bool,
        summary: String
    ) {
        self.id = id
        self.displayName = displayName
        self.shortName = shortName
        self.approximateSize = approximateSize
        self.metalApproximateSize = metalApproximateSize ?? approximateSize
        self.repoID = repoID
        self.hfRepoID = hfRepoID ?? repoID
        self.folderName = folderName
        self.isNano = isNano
        self.summary = summary
    }
}

/// Built-in Cohere Transcribe 2 & 2.0 Nano model catalog, language checks, and
/// `SHA256SUMS` manifest parsing.
public enum CohereModelCatalog {
    public static let engineID = "cohere"
    public static let cohere2BID = "cohere-2.0"
    public static let cohereNanoID = "cohere-2.0-nano"
    public static let recommendedMacDefault = cohere2BID
    public static let attributionNotice = "Cohere Transcribe 2 (Apache 2.0); Metal 4 kernels adapted from cohere-metal (MIT); Core ML fallback quantized by FluidVoice (Apache 2.0)."

    /// 14 ISO 639-1 language codes supported by Cohere Transcribe 2 & 2.0 Nano (`cohere_v2.json`).
    public static let supportedLanguageCodes: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"
    ]

    public static let presets: [CohereModelPreset] = [
        CohereModelPreset(
            id: cohere2BID,
            displayName: "Cohere Transcribe 2 (2B · GPU)",
            shortName: "Transcribe 2 (2B)",
            approximateSize: "~2.1 GB",
            metalApproximateSize: "~2.1 GB",
            repoID: "FluidVoice-Labs/cohere-transcribe-2.0-coreml-8bit",
            hfRepoID: "CohereLabs/cohere-transcribe-2.0",
            folderName: "cohere-2.0",
            isNano: false,
            summary: "Highest accuracy across 14 languages with 10 ms word alignment (native INT8/INT4 Metal 4 GPU on macOS 26+ with zero Neural Engine contention)."
        ),
        CohereModelPreset(
            id: cohereNanoID,
            displayName: "Cohere Transcribe 2.0 Nano",
            shortName: "Transcribe 2.0 Nano",
            approximateSize: "~508 MB",
            metalApproximateSize: "~460 MB",
            repoID: "FluidVoice-Labs/cohere-transcribe-2.0-nano-coreml-8bit",
            hfRepoID: "CohereLabs/cohere-transcribe-2.0-nano",
            folderName: "cohere-2.0-nano",
            isNano: true,
            summary: "Ultra-fast 450M model across 14 languages with 10 ms word alignment (~13 ms dictation on Metal 4 GPU, or 8-bit Core ML ANE fallback)."
        )
    ]

    public struct ChecksumEntry: Equatable, Sendable {
        public let sha256: String
        public let relativePath: String

        public init(sha256: String, relativePath: String) {
            self.sha256 = sha256
            self.relativePath = relativePath
        }
    }

    public static func preset(for variant: String) -> CohereModelPreset? {
        presets.first { $0.id == variant }
    }

    public static func displayName(for variant: String) -> String {
        preset(for: variant)?.displayName ?? variant
    }

    public static func shortName(for variant: String) -> String {
        preset(for: variant)?.shortName ?? variant
    }

    /// Validates an optional explicit locale against Cohere's 14 supported languages (`nil` = automatic).
    public static func supportsLocale(_ locale: Locale?) -> Bool {
        guard let code = locale?.language.languageCode?.identifier.lowercased(), !code.isEmpty else {
            return true
        }
        return supportedLanguageCodes.contains(code)
    }

    /// Maps an optional locale to Cohere's `cohere_v2.json` language key (`"auto"` when `nil`).
    public static func languageKey(for locale: Locale?) -> String {
        guard let code = locale?.language.languageCode?.identifier.lowercased(), !code.isEmpty else {
            return "auto"
        }
        return supportedLanguageCodes.contains(code) ? code : "auto"
    }

    /// Parses a standard `SHA256SUMS` file (`<64-hex>  <relative-path>`), rejecting malformed
    /// digests and any unsafe relative path (`..`, leading `/`, or empty components).
    public static func parseSHA256Sums(_ contents: String) throws -> [ChecksumEntry] {
        var entries: [ChecksumEntry] = []
        var seenPaths = Set<String>()
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            guard let firstSpace = line.firstIndex(where: \.isWhitespace) else {
                throw ChecksumManifestError.malformedLine(line)
            }
            let digest = String(line[..<firstSpace]).lowercased()
            let path = line[firstSpace...].trimmingCharacters(in: .whitespaces)
            guard digest.count == 64, digest.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
                throw ChecksumManifestError.invalidDigest(digest)
            }
            guard isSafeRelativePath(path) else {
                throw ChecksumManifestError.unsafePath(path)
            }
            if seenPaths.insert(path).inserted {
                entries.append(ChecksumEntry(sha256: digest, relativePath: path))
            }
        }
        guard !entries.isEmpty else {
            throw ChecksumManifestError.emptyManifest
        }
        return entries
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            return false
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    public enum ChecksumManifestError: Error, LocalizedError, Equatable, Sendable {
        case emptyManifest
        case malformedLine(String)
        case invalidDigest(String)
        case unsafePath(String)

        public var errorDescription: String? {
            switch self {
            case .emptyManifest: "SHA256SUMS manifest is empty."
            case .malformedLine(let line): "Malformed SHA256SUMS line: \(line)"
            case .invalidDigest(let digest): "Invalid SHA-256 digest: \(digest)"
            case .unsafePath(let path): "Unsafe relative path in SHA256SUMS: \(path)"
            }
        }
    }
}
