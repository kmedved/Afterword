import Foundation

/// Moves an unreadable state file aside (`<name>.corrupt-<timestamp>.<ext>`) so the app can start fresh
/// without destroying the evidence.
public enum CorruptStateBackup {
    @discardableResult
    public static func backUp(_ url: URL, now: Date = Date()) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.isEmpty ? "json" : url.pathExtension
        let stamp = Int(now.timeIntervalSince1970)
        var destination = url.deletingLastPathComponent().appendingPathComponent("\(base).corrupt-\(stamp).\(ext)")
        var suffix = 1
        while fm.fileExists(atPath: destination.path) {
            destination = url.deletingLastPathComponent().appendingPathComponent("\(base).corrupt-\(stamp)-\(suffix).\(ext)")
            suffix += 1
        }
        do {
            try fm.moveItem(at: url, to: destination)
            return destination
        } catch {
            return nil
        }
    }
}
