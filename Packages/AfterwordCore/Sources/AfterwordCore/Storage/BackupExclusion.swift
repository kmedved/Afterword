import Foundation

extension URL {
    /// A new folder on this folder's volume for something that will be moved into it. macOS deletes it later if this
    /// process dies first.
    public func replacementDirectory() throws -> URL {
        try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: self, create: true)
    }

    /// Creates this folder if it isn't there and keeps it out of backups (models download again).
    public func createBackupExcludedDirectory() throws {
        try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
        excludeFromBackup()
    }

    public func excludeFromBackup() {
        var url = self
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
