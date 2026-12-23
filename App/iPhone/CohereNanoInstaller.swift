#if os(iOS)
import AfterwordCore
import Foundation

/// Gets Cohere Transcribe 2.0 Nano into the App Group's `models` folder, in the app only
/// (`PinnedModelInstaller`): the keyboard and the warm session load it from there.
enum CohereNanoInstaller {
    static let model = {
        let release = CohereNanoModel.release
        return PinnedModel(
            name: "Cohere Nano",
            downloadURL: release.downloadURL,
            asset: release.asset,
            bytes: release.bytes,
            sha256: release.sha256,
            folderName: CohereNanoModel.folderName,
            // About 1.33 GB for a moment (upstream); the installed model takes about 440 MB.
            freeSpaceNeeded: 1_500_000_000,
            maximumEntries: 64,
            maximumUnpackedBytes: 600 << 20,
            archiveEntries: CohereNanoModel.archiveEntries,
            packages: [
                (CohereNanoModel.encoderPackageName, release.compiledEncoderName),
                (CohereNanoModel.decoderPackageName, release.compiledDecoderName),
            ],
            requiredFiles: CohereNanoModel.requiredFiles,
            isInstalled: { CohereNanoModel.installed(in: $0) != nil }
        )
    }()

    @discardableResult
    static func install(
        progress: @escaping @Sendable (Double) -> Void = { _ in },
        preparing: @Sendable () -> Void = {}
    ) async throws -> URL {
        guard let root = CohereNanoModelStore.modelsRoot else {
            throw PinnedModelInstaller.InstallError(model: "Cohere Nano", reason: .noAppGroup)
        }
        return try await PinnedModelInstaller.install(model, root: root, progress: progress, preparing: preparing)
    }
}
#endif
