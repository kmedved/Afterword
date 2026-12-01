#if os(iOS)
import Foundation

/// Reads audio and video files staged by the `Afterword-Share` iOS Share Extension inside the shared
/// App Group container (`group.com.kmedved.afterword/SharedInbox/`) and hands them to `AfterwordStore`.
enum SharedInboxService {
    struct StagedItem: Codable, Sendable {
        let id: UUID
        let filename: String
        let suggestedTitle: String?
        let stagedAt: Date
    }

    struct PendingImport: Sendable {
        let item: StagedItem
        let fileURL: URL
        let manifestURL: URL
        let payloadDirectoryURL: URL
    }

    static var appGroupIdentifier: String {
        if let configured = Bundle.main.object(forInfoDictionaryKey: "AfterwordAppGroup") as? String,
           !configured.isEmpty,
           !configured.contains("$(") {
            return configured
        }
        return "group.com.kmedved.afterword"
    }

    static func inboxDirectoryURL() -> URL? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) else {
            return nil
        }
        return container.appendingPathComponent("SharedInbox", isDirectory: true)
    }

    /// Lists all committed `.ready.json` manifests waiting in the shared inbox, oldest first,
    /// and sweeps abandoned partial folders older than one hour.
    static func pendingImports() -> [PendingImport] {
        guard let inboxDir = inboxDirectoryURL() else { return [] }
        let fm = FileManager.default
        guard fm.fileExists(atPath: inboxDir.path),
              let entries = try? fm.contentsOfDirectory(
                  at: inboxDir,
                  includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var committedIDs: Set<String> = []
        var ready: [PendingImport] = []

        for entry in entries where entry.lastPathComponent.hasSuffix(".ready.json") {
            guard let data = try? Data(contentsOf: entry),
                  let item = try? decoder.decode(StagedItem.self, from: data) else {
                // Remove unreadable/corrupt manifest markers so they never loop forever.
                try? fm.removeItem(at: entry)
                continue
            }
            let safeName = URL(fileURLWithPath: item.filename).lastPathComponent
            let payloadDir = inboxDir.appendingPathComponent(item.id.uuidString, isDirectory: true)
            let fileURL = payloadDir.appendingPathComponent(safeName)
            committedIDs.insert(item.id.uuidString)

            if fm.fileExists(atPath: fileURL.path) {
                ready.append(PendingImport(
                    item: item,
                    fileURL: fileURL,
                    manifestURL: entry,
                    payloadDirectoryURL: payloadDir
                ))
            } else {
                // Payload missing: clean up orphaned marker and folder.
                try? fm.removeItem(at: entry)
                try? fm.removeItem(at: payloadDir)
            }
        }

        // Sweep abandoned partial payload folders older than 1 hour without a `.ready.json` marker.
        let cutoff = Date().addingTimeInterval(-3_600)
        for entry in entries {
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            guard !committedIDs.contains(entry.lastPathComponent) else { continue }
            if let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified < cutoff {
                try? fm.removeItem(at: entry)
            }
        }

        return ready.sorted { $0.item.stagedAt < $1.item.stagedAt }
    }

    static func removeStagedItem(_ pending: PendingImport) {
        let fm = FileManager.default
        try? fm.removeItem(at: pending.manifestURL)
        try? fm.removeItem(at: pending.payloadDirectoryURL)
    }
}
#endif
