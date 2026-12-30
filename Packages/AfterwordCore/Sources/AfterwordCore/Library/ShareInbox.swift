import Foundation

/// Something shared to Afterword from another app.
public struct SharedItem: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case recording, note }

    public struct File: Codable, Equatable, Sendable, Identifiable {
        public let id: UUID
        public let name: String
        /// A uniform type identifier.
        public let contentType: String?

        public init(id: UUID = UUID(), name: String, contentType: String?) {
            // Only ever a name, wherever it came from.
            let last = (name as NSString).lastPathComponent
            (self.id, self.contentType) = (id, contentType)
            self.name = ["", "/", ".", ".."].contains(last) ? "Shared File" : last
        }
    }

    /// The recording or note it becomes has this ID, so taking it in twice makes one.
    public let id: UUID
    public let kind: Kind
    public let title: String?
    /// What a note says.
    public let text: String?
    public let files: [File]
    public let stagedAt: Date

    public init(id: UUID = UUID(), kind: Kind, title: String? = nil, text: String? = nil, files: [File] = [], stagedAt: Date = Date()) {
        (self.id, self.kind, self.title, self.text, self.files, self.stagedAt) = (id, kind, title, text, files, stagedAt)
    }

    private enum CodingKeys: String, CodingKey { case id, kind, title = "suggestedTitle", text, files, filename, stagedAt }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .recording
        title = try container.decodeIfPresent(String.self, forKey: .title)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        // A clip shared before notes could be: one file, right in the item's folder.
        files = try container.decodeIfPresent([File].self, forKey: .files)
            ?? [File(id: id, name: container.decode(String.self, forKey: .filename), contentType: nil)]
        stagedAt = try container.decode(Date.self, forKey: .stagedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(text, forKey: .text)
        try container.encode(files, forKey: .files)
        try container.encode(stagedAt, forKey: .stagedAt)
    }
}

/// What was shared to Afterword and waits for the app, in the App Group. The share sheet writes it, the app takes it out.
///
///     SharedInbox/<id>.ready.json       what it is, written last
///     SharedInbox/<id>/<file id>/<name>
///     SharedInbox/<id>.private          the same for the Private section: sealed, and so are its files
///     SharedInbox/<id>/<file id>
///     SharedInbox/private-inbox.pub     what the share sheet seals with (`PrivateInboxKey`). It opens nothing.
public struct ShareInbox: Sendable {
    public let folder: URL

    /// The one in this app's App Group. Nil without that entitlement.
    public static var shared: ShareInbox? {
        KeyboardBridge.appGroupIdentifier()
            .flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }.map(ShareInbox.init(appGroup:))
    }

    public init(appGroup: URL) { folder = appGroup.appendingPathComponent("SharedInbox", isDirectory: true) }

    private var keyURL: URL { folder.appendingPathComponent("private-inbox.pub") }
    private func payload(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func marker(_ id: UUID, isPrivate: Bool) -> URL {
        folder.appendingPathComponent(id.uuidString + (isPrivate ? Self.privateSuffix : Self.readySuffix))
    }

    private static let (readySuffix, privateSuffix) = (".ready.json", ".private")

    // MARK: - The Private section's key

    /// Nil until the Private section was opened on this iPhone.
    public var privateKey: PrivateInboxKey? { (try? Data(contentsOf: keyURL)).flatMap { PrivateInboxKey($0) } }

    public func publish(_ key: PrivateInboxKey) throws {
        guard privateKey != key else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try key.data.write(to: keyURL, options: .atomic)
    }

    // MARK: - The share sheet

    /// Puts a file of an item aside. With `key` it is sealed right away. Call `add` when all of them are there.
    public func addFile(_ source: URL, _ file: SharedItem.File, of id: UUID, sealedWith key: PrivateInboxKey?) throws {
        let destination = location(of: file, in: id, isPrivate: key != nil)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let key {
            try SealedFile.seal(source, to: destination, path: path(of: file, in: id), with: key)
        } else {
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    public func add(_ item: SharedItem, sealedWith key: PrivateInboxKey?) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var data = try AfterwordJSONCoding.makeEncoder().encode(item)
        if let key { data = try SealedFile.seal(data, path: item.id.uuidString, with: key) }
        try data.write(to: marker(item.id, isPrivate: key != nil), options: .atomic)
    }

    /// For something taken in, or given up while it was being added.
    public func remove(_ id: UUID) {
        for url in [marker(id, isPrivate: false), marker(id, isPrivate: true), payload(id)] { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: - The app

    /// What waits for the open library, the oldest first. Leftovers of shares that were cut off go.
    public func pending() -> [SharedItem] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var items: [SharedItem] = []
        for entry in entries where entry.lastPathComponent.hasSuffix(Self.readySuffix) {
            guard let data = try? Data(contentsOf: entry) else { continue }
            guard let item = try? AfterwordJSONCoding.makeDecoder().decode(SharedItem.self, from: data),
                  item.files.allSatisfy({ FileManager.default.fileExists(atPath: url(of: $0, in: item).path) }) else {
                // It would fail every time.
                if let id = UUID(uuidString: String(entry.lastPathComponent.dropLast(Self.readySuffix.count))) { remove(id) }
                continue
            }
            items.append(item)
        }
        let known = Set(items.map(\.id) + pendingPrivate())
        for entry in entries {
            guard let id = UUID(uuidString: entry.lastPathComponent), !known.contains(id),
                  let changed = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  changed < Date().addingTimeInterval(-3_600) else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
        return items.sorted { $0.stagedAt < $1.stagedAt }
    }

    /// What waits for the Private section to be unlocked.
    public func pendingPrivate() -> [UUID] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(Self.privateSuffix) }.compactMap { UUID(uuidString: String($0.dropLast(Self.privateSuffix.count))) }
    }

    /// Where a file of an open item is.
    public func url(of file: SharedItem.File, in item: SharedItem) -> URL { location(of: file, in: item.id, isPrivate: false) }

    public func privateItem(_ id: UUID, with keys: PrivateKeyRing) throws -> SharedItem {
        let data = try SealedFile.open(Data(contentsOf: marker(id, isPrivate: true)), path: id.uuidString, with: keys, .inbox)
        let item = try AfterwordJSONCoding.makeDecoder().decode(SharedItem.self, from: data)
        guard item.id == id else { throw SealedFileError.damaged }
        return item
    }

    /// Opens a file of a private item in `folder`, under its own name, for the caller to delete. The folder has to be there:
    /// once the section has locked it is gone, and nothing is opened anymore.
    public func open(_ file: SharedItem.File, of id: UUID, in folder: URL, with keys: PrivateKeyRing) throws -> URL {
        let place = folder.appendingPathComponent(file.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: false)
        let opened = place.appendingPathComponent(file.name)
        try SealedFile.open(location(of: file, in: id, isPrivate: true), to: opened, path: path(of: file, in: id), with: keys, .inbox)
        return opened
    }

    private func path(of file: SharedItem.File, in id: UUID) -> String { "\(id.uuidString)/\(file.id.uuidString)" }

    private func location(of file: SharedItem.File, in id: UUID, isPrivate: Bool) -> URL {
        let folder = payload(id)
        if file.id == id { return folder.appendingPathComponent(file.name) }
        let place = folder.appendingPathComponent(file.id.uuidString, isDirectory: !isPrivate)
        return isPrivate ? place : place.appendingPathComponent(file.name)
    }
}
