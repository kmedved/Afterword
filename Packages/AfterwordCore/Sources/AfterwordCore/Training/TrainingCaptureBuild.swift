import Foundation

/// What every build knows about personal-build Training Capture (`docs/TRAINING_CAPTURE.md`):
/// where its files live, so a distribution build can delete anything a personal build left
/// behind. The capture code itself compiles only into personal builds: `Distribution.xcconfig`
/// sets `AFTERWORD_DISTRIBUTION`, which removes it from this package, and the apps gate their
/// call sites on `AFTERWORD_OWNER_BUILD`.
public enum TrainingCaptureBuild {
    /// The iPhone's capture folder, relative to the App Group container.
    public static let appGroupRelativePath = "Library/Application Support/Training"
    /// The Mac's vault folder, inside `~/Library/Application Support/Afterword/`.
    public static let vaultFolderName = "TrainingVault"

    /// Whether this build of the package includes the capture code.
    public static var isCaptureCompiled: Bool {
        #if AFTERWORD_DISTRIBUTION
        return false
        #else
        return true
        #endif
    }

    /// Deletes a leftover capture folder. Distribution builds call this at launch; personal
    /// builds never do (they only delete what has expired). A symlink is removed, not followed.
    /// Returns whether anything was there.
    @discardableResult
    public static func removeLeftovers(at url: URL, fileManager: FileManager = .default) -> Bool {
        guard (try? fileManager.attributesOfItem(atPath: url.path)) != nil else { return false }
        try? fileManager.removeItem(at: url)
        return true
    }
}
