import Foundation

// MARK: - Fields

/// What a field on a note holds.
public enum NoteFieldType: String, Codable, Sendable, CaseIterable {
    case rating, number, date, text, bool, select

    public var label: String {
        switch self {
        case .rating: "Rating"
        case .number: "Number"
        case .date: "Date"
        case .text: "Text"
        case .bool: "Yes / No"
        case .select: "Choice"
        }
    }
}

/// One field's value. Numbers are plain decimal text with a point and dates are `YYYY-MM-DD`, so neither depends on a
/// region or time zone.
public enum NoteFieldData: Equatable, Hashable, Sendable {
    case rating(Int)
    case number(String)
    case date(String)
    case text(String)
    case bool(Bool)
    case select(String)

    public var type: NoteFieldType {
        switch self {
        case .rating: .rating
        case .number: .number
        case .date: .date
        case .text: .text
        case .bool: .bool
        case .select: .select
        }
    }

    public var displayText: String {
        switch self {
        case .rating(let stars): String(repeating: "★", count: max(0, min(stars, 5))) + String(repeating: "☆", count: max(0, 5 - stars))
        case .number(let value), .date(let value), .text(let value), .select(let value): value
        case .bool(let value): value ? "Yes" : "No"
        }
    }

    public enum SortKey: Comparable, Sendable {
        case number(Decimal)
        case text(String)

        public static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            switch (lhs, rhs) {
            case (.number(let a), .number(let b)): a < b
            case (.text(let a), .text(let b)): a.localizedStandardCompare(b) == .orderedAscending
            case (.number, .text): true
            case (.text, .number): false
            }
        }
    }

    public var sortKey: SortKey {
        switch self {
        case .rating(let stars): .number(Decimal(stars))
        case .number(let value): .number(NoteFieldFormat.decimal(value) ?? 0)
        case .bool(let value): .number(value ? 1 : 0)
        case .date(let value), .text(let value), .select(let value): .text(value)
        }
    }
}

/// A field a topic suggests for its notes.
public struct NoteFieldDefinition: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var type: NoteFieldType
    /// The choices of a `select` field.
    public var options: [String]

    public init(id: UUID = UUID(), name: String, type: NoteFieldType, options: [String] = []) {
        self.id = id
        self.name = name
        self.type = type
        self.options = options
    }
}

/// A field's value on one note, with the field's name, so it still reads after its topic is gone.
public struct NoteFieldValue: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// The field definition's ID.
    public var id: UUID
    public var name: String
    public var data: NoteFieldData

    public var type: NoteFieldType { data.type }

    public init(id: UUID, name: String, data: NoteFieldData) {
        self.id = id
        self.name = name
        self.data = data
    }

    private enum CodingKeys: String, CodingKey { case id, name, type, value }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        switch try container.decode(NoteFieldType.self, forKey: .type) {
        case .rating: data = .rating(try container.decode(Int.self, forKey: .value))
        case .bool: data = .bool(try container.decode(Bool.self, forKey: .value))
        case .number: data = .number(try container.decode(String.self, forKey: .value))
        case .date: data = .date(try container.decode(String.self, forKey: .value))
        case .text: data = .text(try container.decode(String.self, forKey: .value))
        case .select: data = .select(try container.decode(String.self, forKey: .value))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(data.type, forKey: .type)
        switch data {
        case .rating(let value): try container.encode(value, forKey: .value)
        case .bool(let value): try container.encode(value, forKey: .value)
        case .number(let value), .date(let value), .text(let value), .select(let value): try container.encode(value, forKey: .value)
        }
    }
}

// MARK: - Attachments

/// A file on a note. The note carries this description everywhere; the file itself syncs on its own (`Audio` zone), so
/// an iPhone can show a note without having downloaded what is attached to it.
public struct NoteAttachment: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: UUID
    /// The name shown. Never used to make a path.
    public var filename: String
    /// A uniform type identifier, such as `public.jpeg`.
    public let contentType: String
    /// The stored file's extension, fixed when it was added.
    public let fileExtension: String
    public let byteCount: Int64
    public let sha256: String
    public let addedAt: Date
    public var pixelWidth: Int?
    public var pixelHeight: Int?

    public init(
        id: UUID = UUID(), filename: String, contentType: String, byteCount: Int64, sha256: String, addedAt: Date = Date(),
        pixelWidth: Int? = nil, pixelHeight: Int? = nil
    ) {
        self.id = id
        self.filename = filename
        self.contentType = contentType
        self.fileExtension = Self.safeExtension(of: filename)
        self.byteCount = byteCount
        self.sha256 = sha256
        self.addedAt = AfterwordJSONCoding.millisecondRounded(addedAt)
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    /// The stored file's name in the note's `attachments` folder. Built only from the ID and a checked extension, so a
    /// name that came from another device can't lead anywhere else.
    public var storedFilename: String {
        let ext = Self.safeExtension(of: "x." + fileExtension)
        return ext.isEmpty ? id.uuidString : "\(id.uuidString).\(ext)"
    }

    private static func safeExtension(of filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        return ext.count <= 12 && ext.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) } ? ext : ""
    }
}

// MARK: - Notes

/// Everything about a note but its text, which is beside it as plain Markdown (`note.md`).
public struct NoteManifest: Codable, Equatable, Sendable, Identifiable {
    public static let currentSchemaVersion = 1

    public var schemaVersion = NoteManifest.currentSchemaVersion
    public let id: UUID
    public let createdAt: Date
    /// The last change to what the note says: its text, topics, fields or attachments. Pinning doesn't count.
    public var modifiedAt: Date
    /// SHA-256 of `note.md` as last written here. Text that doesn't match was changed by another program.
    public var textSHA256: String
    public var topicIDs: [UUID] = []
    /// A sub-note's parent. Sub-notes use their parent's topics.
    public var parentID: UUID?
    public var fields: [NoteFieldValue] = []
    public var isPinned = false
    public var attachments: [NoteAttachment] = []
    /// Attachments taken off this note, so a device that still has one can't bring it back.
    public var removedAttachmentIDs: [UUID] = []
    /// The recording this note was made from.
    public var recordingID: UUID?
    /// Nil while there are no earlier versions of the text.
    public var history: NoteHistorySummary?
    public var trashedAt: Date?
    /// Set once, when the note is deleted for good. Nothing clears it.
    public var deletedAt: Date?

    public init(id: UUID = UUID(), createdAt: Date = Date()) {
        self.id = id
        self.createdAt = AfterwordJSONCoding.millisecondRounded(createdAt)
        modifiedAt = self.createdAt
        textSHA256 = NoteText.digest("")
    }

    public var isTombstoned: Bool { deletedAt != nil }
    public var isTrashed: Bool { trashedAt != nil && !isTombstoned }
    public var isLive: Bool { trashedAt == nil && !isTombstoned }

    /// Days a deleted note can be restored.
    public static let recentlyDeletedDays = 30
    /// Those are over. A Mac may be deleting it for good right now, so it can't be restored anymore.
    public var isExpired: Bool {
        isTrashed && trashedAt.map { Date().timeIntervalSince($0) >= Double(Self.recentlyDeletedDays) * 86_400 } == true
    }

    public func field(_ id: UUID) -> NoteFieldValue? { fields.first { $0.id == id } }

    /// Sets one field, or clears it with nil.
    public mutating func setField(_ id: UUID, name: String, data: NoteFieldData?) {
        let index = fields.firstIndex { $0.id == id }
        switch (index, data) {
        case (let index?, let data?): fields[index] = NoteFieldValue(id: id, name: name, data: data)
        case (let index?, nil): fields.remove(at: index)
        case (nil, let data?): fields.append(NoteFieldValue(id: id, name: name, data: data))
        case (nil, nil): break
        }
    }

    public mutating func removeAttachment(_ id: UUID) {
        guard attachments.contains(where: { $0.id == id }) else { return }
        attachments.removeAll { $0.id == id }
        removedAttachmentIDs.append(id)
    }

    /// What is left of a note deleted for good: enough to keep its ID from ever coming back.
    public func strippedTombstone(deletedAt date: Date) -> NoteManifest {
        var tombstone = NoteManifest(id: id, createdAt: createdAt)
        tombstone.modifiedAt = modifiedAt
        tombstone.trashedAt = trashedAt
        tombstone.removedAttachmentIDs = removedAttachmentIDs + attachments.map(\.id)
        tombstone.deletedAt = AfterwordJSONCoding.millisecondRounded(deletedAt ?? date)
        return tombstone
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, createdAt, modifiedAt, textSHA256, topicIDs, parentID, fields, isPinned, attachments
        case removedAttachmentIDs, recordingID, history, trashedAt, deletedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        id = try container.decode(UUID.self, forKey: .id)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        modifiedAt = try container.decode(Date.self, forKey: .modifiedAt)
        textSHA256 = try container.decodeIfPresent(String.self, forKey: .textSHA256) ?? NoteText.digest("")
        topicIDs = try container.decodeIfPresent([UUID].self, forKey: .topicIDs) ?? []
        parentID = try container.decodeIfPresent(UUID.self, forKey: .parentID)
        fields = try container.decodeIfPresent([NoteFieldValue].self, forKey: .fields) ?? []
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        attachments = try container.decodeIfPresent([NoteAttachment].self, forKey: .attachments) ?? []
        removedAttachmentIDs = try container.decodeIfPresent([UUID].self, forKey: .removedAttachmentIDs) ?? []
        recordingID = try container.decodeIfPresent(UUID.self, forKey: .recordingID)
        history = try container.decodeIfPresent(NoteHistorySummary.self, forKey: .history)
        trashedAt = try container.decodeIfPresent(Date.self, forKey: .trashedAt)
        deletedAt = try container.decodeIfPresent(Date.self, forKey: .deletedAt)
    }
}

/// A note as it is on this device.
public struct StoredNote: Equatable, Sendable, Identifiable {
    public var manifest: NoteManifest
    /// Markdown. Its first line is the title.
    public var text: String
    /// The attachments whose files are on this device.
    public internal(set) var localAttachmentIDs: Set<UUID>

    public init(manifest: NoteManifest, text: String, localAttachmentIDs: Set<UUID> = []) {
        self.manifest = manifest
        self.text = text
        self.localAttachmentIDs = localAttachmentIDs
    }

    public var id: UUID { manifest.id }
    public var createdAt: Date { manifest.createdAt }
    public var modifiedAt: Date { manifest.modifiedAt }
    public var topicIDs: [UUID] { manifest.topicIDs }
    public var parentID: UUID? { manifest.parentID }
    public var fields: [NoteFieldValue] { manifest.fields }
    public var isPinned: Bool { manifest.isPinned }
    public var attachments: [NoteAttachment] { manifest.attachments }
    public var title: String { NoteText.title(of: text) }
    public var preview: String { NoteText.preview(of: text) }
}

// MARK: - Topics

public struct NoteTopicTemplate: Codable, Equatable, Hashable, Sendable {
    /// Fields suggested for the topic's notes.
    public var noteFields: [NoteFieldDefinition]
    /// What a note's sub-notes are called here ("Visits"), and the fields they get.
    public var entryLabel: String?
    public var entryFields: [NoteFieldDefinition]

    public init(noteFields: [NoteFieldDefinition] = [], entryLabel: String? = nil, entryFields: [NoteFieldDefinition] = []) {
        self.noteFields = noteFields
        self.entryLabel = entryLabel
        self.entryFields = entryFields
    }

    public var isEmpty: Bool { noteFields.isEmpty && entryFields.isEmpty && (entryLabel ?? "").isEmpty }
}

/// A section of the binder. Topics nest, and a note can be in several.
public struct NoteTopic: Codable, Equatable, Hashable, Sendable, Identifiable {
    public static let currentSchemaVersion = 1

    public var schemaVersion = NoteTopic.currentSchemaVersion
    public let id: UUID
    public var name: String
    public var parentID: UUID?
    /// An SF Symbol name.
    public var icon: String?
    /// A color's name in the binder's palette.
    public var color: String?
    public var template: NoteTopicTemplate?
    public let createdAt: Date
    public var modifiedAt: Date
    /// Set once, when the topic is deleted. Nothing clears it.
    public var deletedAt: Date?

    public init(
        id: UUID = UUID(), name: String, parentID: UUID? = nil, icon: String? = nil, color: String? = nil,
        template: NoteTopicTemplate? = nil, createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.icon = icon
        self.color = color
        self.template = template
        self.createdAt = AfterwordJSONCoding.millisecondRounded(createdAt)
        modifiedAt = self.createdAt
    }

    public var isTombstoned: Bool { deletedAt != nil }
}

// MARK: - Text

/// Reading and splitting a note's Markdown.
public enum NoteText {
    public static func digest(_ text: String) -> String { AudioDigest.sha256Hex(data: Data(text.utf8)) }

    /// The first line that says something, without heading marks.
    public static func title(of text: String) -> String {
        guard let line = titleLine(of: text) else { return "" }
        return text[line].trimmingCharacters(in: .whitespaces).drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
    }

    /// What follows the title, on one line. As much as a list shows, however long the note is.
    public static func preview(of text: String, limit: Int = 300) -> String {
        guard let line = titleLine(of: text) else { return "" }
        return text[line.upperBound...].prefix(limit * 2).split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func titleLine(of text: String) -> Range<String.Index>? {
        var start = text.startIndex
        while start < text.endIndex {
            let end = text[start...].firstIndex(of: "\n") ?? text.endIndex
            if text[start..<end].contains(where: { !$0.isWhitespace }) { return start..<end }
            start = end < text.endIndex ? text.index(after: end) : end
        }
        return nil
    }

    /// The title line and the text under it, for editors that show them apart.
    public static func split(_ text: String) -> (title: String, body: String) {
        guard let newline = text.firstIndex(of: "\n") else { return (text, "") }
        return (String(text[..<newline]), String(text[text.index(after: newline)...]))
    }

    /// The reverse of `split`. An empty title over a body keeps its line, so the body's first line isn't taken for one.
    public static func join(title: String, body: String) -> String {
        body.isEmpty ? title : title + "\n" + body
    }

    /// `text` with `addition` after it, on a line of its own.
    public static func appending(_ addition: String, to text: String) -> String {
        guard !text.isEmpty else { return addition }
        return text.trimmingSuffix { $0.isNewline } + "\n" + addition
    }

    /// Adds `suffix` to the title line.
    public static func titled(_ text: String, adding suffix: String) -> String {
        var lines = text.components(separatedBy: "\n")
        guard let index = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return suffix + "\n" + text }
        lines[index] = lines[index].trimmingSuffix { $0.isWhitespace } + " " + suffix
        return lines.joined(separator: "\n")
    }

    /// True for a note with nothing in it but blank lines and list markers.
    public static func isEffectivelyEmpty(_ text: String) -> Bool {
        text.components(separatedBy: "\n").allSatisfy { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty || MarkdownListMarker(line: trimmed + " ")?.isEmptyItem == true
        }
    }
}

private extension String {
    func trimmingSuffix(while drops: (Character) -> Bool) -> String {
        var end = endIndex
        while end > startIndex, drops(self[index(before: end)]) { end = index(before: end) }
        return String(self[..<end])
    }
}
