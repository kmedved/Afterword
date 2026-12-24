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

    /// Deletes what is in this folder and was last changed before `cutoff`.
    public func removeContents(changedBefore cutoff: Date) {
        let fm = FileManager.default
        for item in (try? fm.contentsOfDirectory(at: self, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let changed = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if changed ?? .distantPast < cutoff { try? fm.removeItem(at: item) }
        }
    }

    public func excludeFromBackup() {
        var url = self
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

extension Data {
    /// Replaces the file at `url` in one step, readable by its owner only from its first moment. (A plain atomic write
    /// takes the usual permissions until they are changed.)
    public func writePrivately(to url: URL) throws {
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temporary.path, contents: self, attributes: [.posixPermissions: 0o600]),
              rename(temporary.path, url.path) == 0 else {
            try? fm.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
    }
}

extension JSONEncoder {
    convenience init(_ formatting: OutputFormatting) {
        self.init()
        outputFormatting = formatting
    }
}

extension Bundle {
    /// A build setting that Info.plist passes on, or nil when it is missing, empty or not filled in (`$(…)`).
    func buildSetting(_ key: String) -> String? {
        let value = (object(forInfoDictionaryKey: key) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty || value.contains("$(") ? nil : value
    }
}
