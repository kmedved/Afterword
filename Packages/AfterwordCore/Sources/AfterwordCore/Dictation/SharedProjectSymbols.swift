import Foundation

/// The Macs' pinned-project identifiers on the iPhone, in the App Group: the app writes what CloudKit brings, and the
/// keyboard and the warm session read them for cleanup.
public struct SharedProjectSymbols: Codable, Equatable, Sendable {
    /// What the keyboard gets, from all Macs together.
    public static let maxSymbols = 80
    static let fileName = "project-symbols.json"

    public struct Host: Codable, Equatable, Sendable {
        public var symbols: [String]
        public var updatedAt: Date

        public init(symbols: [String], updatedAt: Date) {
            self.symbols = symbols
            self.updatedAt = updatedAt
        }
    }

    /// Each Mac's list, by its host ID.
    public private(set) var hosts: [String: Host] = [:]

    public init() {}

    /// Takes on a Mac's list (nil: it's gone). Returns whether anything changed; an older list than the one kept doesn't.
    @discardableResult
    public mutating func apply(_ host: Host?, from hostID: String) -> Bool {
        if let host, let kept = hosts[hostID], kept.updatedAt > host.updatedAt { return false }
        let before = hosts
        hosts[hostID] = host.flatMap { host in
            let symbols = Array(host.symbols.filter(ProjectVocabularyScanner.isMultiPartIdentifier).prefix(Self.maxSymbols))
            return symbols.isEmpty ? nil : Host(symbols: symbols, updatedAt: host.updatedAt)
        }
        return hosts != before
    }

    /// The Macs' lists by turns, the most recently updated Mac first, each name once: the head of every Mac's list is
    /// its best, so a second Mac isn't crowded out.
    public var symbols: [String] {
        let lists = hosts.sorted { ($0.value.updatedAt, $1.key) > ($1.value.updatedAt, $0.key) }.map(\.value.symbols)
        var seen = Set<String>()
        var merged: [String] = []
        for index in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where index < list.count && seen.insert(list[index].lowercased()).inserted {
                merged.append(list[index])
            }
        }
        return Array(merged.prefix(Self.maxSymbols))
    }

    public static func load(bridge: KeyboardBridge?) -> SharedProjectSymbols {
        guard let url = bridge.map(url), let data = try? Data(contentsOf: url) else { return SharedProjectSymbols() }
        return (try? JSONDecoder().decode(SharedProjectSymbols.self, from: data)) ?? SharedProjectSymbols()
    }

    public func save(bridge: KeyboardBridge) throws {
        try FileManager.default.createDirectory(at: bridge.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).writePrivately(to: Self.url(bridge))
    }

    private static func url(_ bridge: KeyboardBridge) -> URL {
        bridge.directory.appendingPathComponent(fileName, isDirectory: false)
    }
}
