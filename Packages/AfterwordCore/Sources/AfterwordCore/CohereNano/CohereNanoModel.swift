#if os(iOS)
import Foundation

/// Cohere Transcribe 2.0 Nano's files on disk (adapted from anomalyco/hex's
/// `CohereNanoModelStore`, MIT): one pinned release asset from Hex holding the pre-quantized 35 s
/// `int8` Core ML encoder and external-embedding decoder (an Apache-2.0 conversion of
/// CohereLabs/cohere-transcribe-2.0-nano; see THIRD_PARTY_NOTICES.md), compiled into one folder.
/// Afterword's app downloads and compiles it; the keyboard, the app's warm session and other apps
/// reading the shared-speech copy (`SharedSpeechExport.installedCohereNano(in:)`) only load a
/// folder `installed(in:)` accepts, never making a network request or compiling a package.
public enum CohereNanoModel {
    public struct Release: Equatable, Sendable {
        public let tag: String
        public let asset: String
        public let bytes: Int64
        public let sha256: String

        public init(tag: String, asset: String, bytes: Int64, sha256: String) {
            self.tag = tag
            self.asset = asset
            self.bytes = bytes
            self.sha256 = sha256
        }

        public var downloadURL: URL {
            URL(string: "https://github.com/anomalyco/hex/releases/download/\(tag)/\(asset)")!
        }

        public var compiledEncoderName: String { "CohereNanoEncoder.\(sha256.prefix(16)).mlmodelc" }
        public var compiledDecoderName: String { "CohereNanoDecoder.\(sha256.prefix(16)).mlmodelc" }
    }

    public static let release = Release(
        tag: "ios-cohere-nano-v1",
        asset: "CohereTranscribe2Nano-v1-int8.zip",
        bytes: 417_967_250,
        sha256: "4bfe3d3d008bb4637cd9124ebf4f4c1548b7bc7c7a83ed23cf5c557ac170ca76"
    )

    public static let folderName = "cohere-nano-v1"
    public static let encoderPackageName = "CohereNanoEncoder.mlpackage"
    public static let decoderPackageName = "CohereNanoDecoder.mlpackage"
    public static let embedTokensName = "embed_tokens_16384x1024_i8.bin"
    public static let embedScalesName = "embed_scales_16384_f16.bin"
    public static let ropeCosName = "dec_rope_cos_256x128_f16.bin"
    public static let ropeSinName = "dec_rope_sin_256x128_f16.bin"
    public static let melFiltersName = "mel_filters_128x257_f32.bin"
    public static let tokenizerName = "tokenizer.json"
    public static let metadataName = "metadata.json"
    public static let licensesName = "LICENSES.md"
    /// Written last, holding `release.sha256`, so nothing loads a partial folder.
    public static let completeMarker = ".complete"

    public static let requiredFiles = [
        embedTokensName,
        embedScalesName,
        ropeCosName,
        ropeSinName,
        melFiltersName,
        tokenizerName,
        metadataName,
        licensesName,
    ]

    /// The exact top-level entries the release zip may hold.
    public static let archiveEntries = [encoderPackageName, decoderPackageName] + requiredFiles

    public struct Installed: Equatable, Sendable {
        /// The release this folder holds (its `.complete` marker: the release's checksum). A caller
        /// that keeps a runner loaded reloads only when this changes.
        public let version: String
        public let directory: URL
        public let encoder: URL
        public let decoder: URL
        public let embedTokens: URL
        public let embedScales: URL
        public let ropeCos: URL
        public let ropeSin: URL
        public let melFilters: URL
        public let tokenizer: URL
    }

    /// The model in `directory` when the `.complete` marker names `release`, both compiled
    /// `.mlmodelc` folders for it are there, and so is every sidecar file.
    public static func installed(in directory: URL, release: Release = release) -> Installed? {
        let fm = FileManager.default
        guard let marker = try? String(contentsOf: directory.appendingPathComponent(completeMarker), encoding: .utf8),
              marker.trimmingCharacters(in: .whitespacesAndNewlines) == release.sha256 else {
            return nil
        }
        let encoder = directory.appendingPathComponent(release.compiledEncoderName, isDirectory: true)
        let decoder = directory.appendingPathComponent(release.compiledDecoderName, isDirectory: true)
        guard isDirectory(encoder, fm), isDirectory(decoder, fm),
              requiredFiles.allSatisfy({ isRegularFile(directory.appendingPathComponent($0), fm) }) else {
            return nil
        }
        return Installed(
            version: release.sha256,
            directory: directory,
            encoder: encoder,
            decoder: decoder,
            embedTokens: directory.appendingPathComponent(embedTokensName),
            embedScales: directory.appendingPathComponent(embedScalesName),
            ropeCos: directory.appendingPathComponent(ropeCosName),
            ropeSin: directory.appendingPathComponent(ropeSinName),
            melFilters: directory.appendingPathComponent(melFiltersName),
            tokenizer: directory.appendingPathComponent(tokenizerName)
        )
    }

    private static func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isFolder: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    private static func isRegularFile(_ url: URL, _ fm: FileManager) -> Bool {
        var isFolder: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isFolder) && !isFolder.boolValue
    }
}
#endif
