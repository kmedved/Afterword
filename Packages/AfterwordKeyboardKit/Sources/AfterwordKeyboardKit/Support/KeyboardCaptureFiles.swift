import Foundation

/// The keyboard's temporary capture files: one per in-keyboard dictation in the extension's own
/// temporary directory, deleted once transcribed. They never reach the recordings library or
/// iCloud.
///
/// Every WAV being captured or transcribed is `protect`ed in a process-wide set, so a sweep by a
/// newer keyboard controller in the same process (iOS makes a new one for each presentation)
/// never deletes an earlier controller's WAV before Apple Speech has read it.
public enum KeyboardCaptureFiles {
    public static let prefix = "afterword-keyboard-"
    /// A dictation in the Private section, so its WAV says so even without its record.
    private static let privatePrefix = prefix + "private-"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var protected: Set<String> = []

    /// A new capture file's URL (not yet created) in `directory`.
    public static func makeURL(isPrivate: Bool = false, in directory: URL = FileManager.default.temporaryDirectory) -> URL {
        directory
            .appendingPathComponent("\(isPrivate ? privatePrefix : prefix)\(UUID().uuidString)")
            .appendingPathExtension("wav")
    }

    static func isPrivate(_ fileName: String) -> Bool { fileName.hasPrefix(privatePrefix) }

    /// Keeps `url` from every sweep until `unprotect(_:)` (or `discard(_:)`).
    public static func protect(_ url: URL) {
        _ = lock.withLock { protected.insert(key(url)) }
    }

    public static func unprotect(_ url: URL) {
        _ = lock.withLock { protected.remove(key(url)) }
    }

    public static func isProtected(_ url: URL) -> Bool {
        lock.withLock { protected.contains(key(url)) }
    }

    /// The name of a WAV set apart (`setApart`).
    static func setApartURL(_ url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("set-apart.wav")
    }

    /// Renames a WAV whose record couldn't be saved, so any later keyboard still knows that only the strip's Retry may
    /// transcribe it. A full disk allows that, unlike a file beside it. Returns whether it could.
    static func setApart(_ url: URL) -> Bool {
        let renamed = setApartURL(url)
        guard (try? FileManager.default.moveItem(at: url, to: renamed)) != nil else { return false }
        protect(renamed)
        unprotect(url)
        return true
    }

    /// Deletes a capture file that is done with, and stops protecting it.
    public static func discard(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        unprotect(url)
    }

    /// Deletes every unprotected capture file right away: one left by a keyboard iOS terminated
    /// mid-dictation holds speech and must not linger. Returns how many went.
    @discardableResult
    public static func sweepStale(in directory: URL = FileManager.default.temporaryDirectory) -> Int {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".wav") {
            let url = directory.appendingPathComponent(name)
            guard !isProtected(url) else { continue }
            if (try? fileManager.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    private static func key(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
