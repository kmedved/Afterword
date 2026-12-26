import Foundation
import Synchronization

/// One finished dictation, kept a few minutes as background for the next one's cleanup.
public struct RecentDictation: Codable, Equatable, Sendable {
    public var text: String
    /// Unix time.
    public var at: TimeInterval

    public init(text: String, at: TimeInterval = Date().timeIntervalSince1970) {
        self.text = text
        self.at = at
    }
}

/// The last five minutes' finished dictations, so cleanup can tell that "shock walk" means the "shot clock" of a minute
/// ago. In memory, and with a `fileURL` (the iPhone's App Group) also on disk, where the keyboard and the app's warm
/// session read the same list.
public final class RecentDictationContextStore: Sendable {
    public static let maxEntries = 5
    public static let maxAge: TimeInterval = 5 * 60
    public static let maxCharacters = 240
    static let fileName = "recent-dictations.json"

    private let fileURL: URL?
    private let entries = Mutex<[RecentDictation]>([])

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
    }

    /// The list the keyboard and the app share.
    public convenience init(bridge: KeyboardBridge) {
        self.init(fileURL: bridge.directory.appendingPathComponent(Self.fileName, isDirectory: false))
    }

    /// Keeps `text`'s first `maxCharacters`; never one from a secure field or a password manager.
    public func record(_ text: String, isSecureTarget: Bool, appBundleID: String? = nil, now: Date = Date()) {
        let text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxCharacters))
        guard !text.isEmpty, !isSecureTarget,
              appBundleID == nil || !DictationPrivacyDenyList.isDenied(bundleID: appBundleID) else { return }
        entries.withLock { entries in
            entries = Self.merged(load() ?? entries, [RecentDictation(text: text, at: now.timeIntervalSince1970)], now: now)
            save(entries)
        }
    }

    /// The dictations still recent at `now`, newest last. `others`: ones from the speaker's other devices.
    public func recent(with others: [RecentDictation] = [], now: Date = Date()) -> [String] {
        entries.withLock { entries in
            let kept = load() ?? entries
            entries = Self.merged(kept, [], now: now)
            if entries != kept { save(entries) }
            return Self.merged(entries, others, now: now).map(\.text)
        }
    }

    public func removeAll() {
        entries.withLock { entries in
            entries = []
            save(entries)
        }
    }

    /// Both lists' recent entries by time, each text once, the newest `maxEntries`.
    private static func merged(_ mine: [RecentDictation], _ others: [RecentDictation], now: Date) -> [RecentDictation] {
        let now = now.timeIntervalSince1970
        var seen = Set<String>()
        let newestFirst = (mine + others).sorted { $0.at > $1.at }.filter {
            // A minute ahead allows for another device's clock.
            now - $0.at < maxAge && $0.at - now < 60 && seen.insert($0.text).inserted
        }
        return newestFirst.prefix(maxEntries).reversed()
    }

    private func load() -> [RecentDictation]? {
        guard let fileURL else { return nil }
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? JSONDecoder().decode([RecentDictation].self, from: data)) ?? []
    }

    /// The App Group refuses writes without Full Access; the list then stays empty.
    private func save(_ entries: [RecentDictation]) {
        guard let fileURL else { return }
        guard !entries.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).writePrivately(to: fileURL)
    }
}
