// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum ItemType: UInt8, Sendable, Codable {
    case note = 1
    /// Called "folder" in format v1 payloads; a topic since v2.
    case topic = 2
}

// MARK: - Properties

/// The kinds of field a note can carry. Values are stored in forms that don't
/// drift: ratings as integers, numbers as decimal strings, dates as local
/// calendar days ("YYYY-MM-DD").
public enum PropertyType: String, Codable, Sendable, CaseIterable {
    case rating
    case number
    case date
    case text
    case bool
    case select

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

public enum PropertyData: Equatable, Hashable, Sendable {
    /// 1 to 5.
    case rating(Int)
    /// A decimal number written out, e.g. "42.50", so it never picks up
    /// floating-point noise.
    case number(String)
    /// "YYYY-MM-DD", a calendar day without a time zone.
    case date(String)
    case text(String)
    case bool(Bool)
    case select(String)

    public var type: PropertyType {
        switch self {
        case .rating: .rating
        case .number: .number
        case .date: .date
        case .text: .text
        case .bool: .bool
        case .select: .select
        }
    }

    /// Plain-text form, used for search and Markdown export.
    public var displayText: String {
        switch self {
        case .rating(let stars): String(repeating: "★", count: max(0, min(stars, 5))) + String(repeating: "☆", count: max(0, 5 - stars))
        case .number(let value): value
        case .date(let value): value
        case .text(let value): value
        case .bool(let value): value ? "Yes" : "No"
        case .select(let value): value
        }
    }

    /// Value for sorting. Numbers and ratings sort numerically, the rest as text.
    public var sortKey: SortKey {
        switch self {
        case .rating(let stars): .number(Decimal(stars))
        case .number(let value): .number(Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) ?? 0)
        case .bool(let value): .number(value ? 1 : 0)
        case .date(let value), .text(let value), .select(let value): .text(value)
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
}

/// A field a topic's template defines.
public struct PropertyDefinition: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var type: PropertyType
    /// Choices for `.select`.
    public var options: [String]

    public init(id: UUID = UUID(), name: String, type: PropertyType, options: [String] = []) {
        self.id = id
        self.name = name
        self.type = type
        self.options = options
    }

    enum CodingKeys: String, CodingKey { case id, name, type, options }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        type = try container.decode(PropertyType.self, forKey: .type)
        options = try container.decodeIfPresent([String].self, forKey: .options) ?? []
    }
}

/// One field value on a note. Name and type are stored with the value, so a
/// note still reads correctly after its topic is renamed, changed or deleted.
public struct PropertyValue: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// The `PropertyDefinition.id` it came from, or a fresh ID for an ad-hoc field.
    public var id: UUID
    public var name: String
    public var data: PropertyData

    public var type: PropertyType { data.type }

    public init(id: UUID, name: String, data: PropertyData) {
        self.id = id
        self.name = name
        self.data = data
    }

    enum CodingKeys: String, CodingKey { case id, name, type, value }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        switch try container.decode(PropertyType.self, forKey: .type) {
        case .rating: data = .rating(try container.decode(Int.self, forKey: .value))
        case .number: data = .number(try container.decode(String.self, forKey: .value))
        case .date: data = .date(try container.decode(String.self, forKey: .value))
        case .text: data = .text(try container.decode(String.self, forKey: .value))
        case .bool: data = .bool(try container.decode(Bool.self, forKey: .value))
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
        case .number(let value), .date(let value), .text(let value), .select(let value): try container.encode(value, forKey: .value)
        case .bool(let value): try container.encode(value, forKey: .value)
        }
    }
}

/// Optional structure for a topic: fields for its notes, and a label and
/// fields for sub-notes of those notes.
public struct TopicTemplate: Codable, Equatable, Sendable {
    public var noteFields: [PropertyDefinition]
    /// What sub-notes are called in this topic ("Dishes", "Quotes", "Logs").
    public var entryLabel: String?
    public var entryFields: [PropertyDefinition]

    public init(noteFields: [PropertyDefinition] = [], entryLabel: String? = nil, entryFields: [PropertyDefinition] = []) {
        self.noteFields = noteFields
        self.entryLabel = entryLabel
        self.entryFields = entryFields
    }

    public var isEmpty: Bool {
        noteFields.isEmpty && entryFields.isEmpty && (entryLabel ?? "").isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case noteFields = "note_fields", entryLabel = "entry_label", entryFields = "entry_fields"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        noteFields = try container.decodeIfPresent([PropertyDefinition].self, forKey: .noteFields) ?? []
        entryLabel = try container.decodeIfPresent(String.self, forKey: .entryLabel)
        entryFields = try container.decodeIfPresent([PropertyDefinition].self, forKey: .entryFields) ?? []
    }
}

// MARK: - Payloads

/// Plaintext of a note revision. Encoded as JSON (sorted keys), then framed,
/// padded and encrypted. Readers accept payload versions up to `currentVersion`
/// and ignore unknown keys; a newer `v` is rejected rather than half-read.
/// Writers always write `currentVersion`.
///
/// v1 had a single `folder`; v2 replaces it with `topics`, and adds `parent`
/// (sub-notes) and `properties`. v3 adds `attachments`.
public struct NoteContent: Codable, Equatable, Sendable {
    public static let currentVersion = 3

    public var text: String
    /// Topics this note is filed under. Empty for sub-notes, which take
    /// their topics from the parent.
    public var topicIDs: [UUID]
    /// Set for a sub-note.
    public var parentID: UUID?
    public var properties: [PropertyValue]
    /// v1 field, kept so older payloads round-trip. The app uses topics instead.
    public var tags: [String]
    public var pinned: Bool
    public var createdMs: Int64
    public var modifiedMs: Int64
    /// Files attached to the note, in the order shown (v3).
    public var attachments: [NoteAttachment]

    public init(
        text: String,
        topicIDs: [UUID] = [],
        parentID: UUID? = nil,
        properties: [PropertyValue] = [],
        tags: [String] = [],
        pinned: Bool = false,
        createdMs: Int64,
        modifiedMs: Int64,
        attachments: [NoteAttachment] = []
    ) {
        self.text = text
        self.topicIDs = topicIDs
        self.parentID = parentID
        self.properties = properties
        self.tags = tags
        self.pinned = pinned
        self.createdMs = createdMs
        self.modifiedMs = modifiedMs
        self.attachments = attachments
    }

    /// Every blob this content refers to: each attachment and its thumbnail.
    public var blobIDs: [UUID] {
        attachments.flatMap { [$0.id] + ($0.thumbnail.map { [$0.id] } ?? []) }
    }

    /// The first non-empty line, trimmed and without leading Markdown heading marks.
    public var title: String {
        let firstLine = text.split(separator: "\n", omittingEmptySubsequences: true)
            .lazy.map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        return String(firstLine.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
    }

    /// Text after the title line, collapsed to one line, for list previews.
    public var preview: String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !lines.isEmpty { lines.removeFirst() }
        return lines.joined(separator: " ")
    }

    public func property(_ id: UUID) -> PropertyValue? {
        properties.first { $0.id == id }
    }

    /// Sets, replaces or (with `nil`) removes a field value.
    public mutating func setProperty(_ id: UUID, name: String, data: PropertyData?) {
        if let index = properties.firstIndex(where: { $0.id == id }) {
            if let data { properties[index] = PropertyValue(id: id, name: name, data: data) } else { properties.remove(at: index) }
        } else if let data {
            properties.append(PropertyValue(id: id, name: name, data: data))
        }
    }

    enum CodingKeys: String, CodingKey {
        case version = "v", text, folder, topics, parent, properties, tags, pinned, createdMs = "created", modifiedMs = "modified"
        case attachments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version <= Self.currentVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "note payload version \(version)")
        }
        text = try container.decode(String.self, forKey: .text)
        if let topics = try container.decodeIfPresent([UUID].self, forKey: .topics) {
            topicIDs = topics
        } else if let folder = try container.decodeIfPresent(UUID.self, forKey: .folder) {
            topicIDs = [folder]
        } else {
            topicIDs = []
        }
        parentID = try container.decodeIfPresent(UUID.self, forKey: .parent)
        properties = try container.decodeIfPresent([PropertyValue].self, forKey: .properties) ?? []
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        createdMs = try container.decode(Int64.self, forKey: .createdMs)
        modifiedMs = try container.decode(Int64.self, forKey: .modifiedMs)
        attachments = try container.decodeIfPresent([NoteAttachment].self, forKey: .attachments) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        if !attachments.isEmpty { try container.encode(attachments, forKey: .attachments) }
        try container.encode(text, forKey: .text)
        try container.encode(topicIDs, forKey: .topics)
        try container.encodeIfPresent(parentID, forKey: .parent)
        try container.encode(properties, forKey: .properties)
        try container.encode(tags, forKey: .tags)
        try container.encode(pinned, forKey: .pinned)
        try container.encode(createdMs, forKey: .createdMs)
        try container.encode(modifiedMs, forKey: .modifiedMs)
    }
}

/// A file attached to a note (payload v3). The file is a separate encrypted
/// blob (docs/FORMAT.md §14) named by `id`; the only copy of its key is
/// here, inside the note's encrypted payload, so only someone who can read
/// the note can read the file, and erasing the note's revisions leaves the
/// blob unreadable.
public struct NoteAttachment: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// A small preview image, stored as its own blob.
    public struct Thumbnail: Codable, Equatable, Hashable, Sendable {
        public var id: UUID
        public var key: Data
        public init(id: UUID, key: Data) {
            self.id = id
            self.key = key
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            key = try container.decode(Data.self, forKey: .key)
            guard key.count == 32 else {
                throw DecodingError.dataCorruptedError(forKey: .key, in: container, debugDescription: "thumbnail key length")
            }
        }

        enum CodingKeys: String, CodingKey { case id, key }
    }

    /// The blob ID.
    public var id: UUID
    /// The file name as shown, for example "Receipt.pdf".
    public var name: String
    /// A Uniform Type Identifier, for example "public.jpeg".
    public var type: String
    /// Plaintext size in bytes.
    public var size: Int64
    /// The blob's 32-byte key.
    public var key: Data
    public var createdMs: Int64
    /// Pixel size, for images.
    public var width: Int?
    public var height: Int?
    public var thumbnail: Thumbnail?

    public init(id: UUID, name: String, type: String, size: Int64, key: Data, createdMs: Int64,
                width: Int? = nil, height: Int? = nil, thumbnail: Thumbnail? = nil) {
        self.id = id
        self.name = name
        self.type = type
        self.size = size
        self.key = key
        self.createdMs = createdMs
        self.width = width
        self.height = height
        self.thumbnail = thumbnail
    }

    enum CodingKeys: String, CodingKey {
        case id, name, type, size, key, createdMs = "created", width, height, thumbnail
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        type = try container.decode(String.self, forKey: .type)
        size = try container.decode(Int64.self, forKey: .size)
        key = try container.decode(Data.self, forKey: .key)
        createdMs = try container.decode(Int64.self, forKey: .createdMs)
        width = try container.decodeIfPresent(Int.self, forKey: .width)
        height = try container.decodeIfPresent(Int.self, forKey: .height)
        thumbnail = try container.decodeIfPresent(Thumbnail.self, forKey: .thumbnail)
        guard key.count == 32 else {
            throw DecodingError.dataCorruptedError(forKey: .key, in: container, debugDescription: "attachment key length")
        }
        guard size >= 0 else {
            throw DecodingError.dataCorruptedError(forKey: .size, in: container, debugDescription: "attachment size")
        }
    }
}

/// Plaintext of a topic revision (a "folder" in v1 payloads).
public struct TopicContent: Codable, Equatable, Sendable {
    public static let currentVersion = 2

    public var name: String
    /// The parent topic, for nesting.
    public var parentID: UUID?
    /// An SF Symbol name.
    public var icon: String?
    /// A semantic color token ("blue", "amber", "sage"...), not a raw color,
    /// so light and dark mode both work.
    public var color: String?
    public var template: TopicTemplate?
    public var createdMs: Int64
    public var modifiedMs: Int64

    public init(
        name: String,
        parentID: UUID? = nil,
        icon: String? = nil,
        color: String? = nil,
        template: TopicTemplate? = nil,
        createdMs: Int64,
        modifiedMs: Int64
    ) {
        self.name = name
        self.parentID = parentID
        self.icon = icon
        self.color = color
        self.template = template
        self.createdMs = createdMs
        self.modifiedMs = modifiedMs
    }

    enum CodingKeys: String, CodingKey {
        case version = "v", name, parentID = "parent", icon, color, template, createdMs = "created", modifiedMs = "modified"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .version)
        guard version <= Self.currentVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: container, debugDescription: "topic payload version \(version)")
        }
        name = try container.decode(String.self, forKey: .name)
        parentID = try container.decodeIfPresent(UUID.self, forKey: .parentID)
        icon = try container.decodeIfPresent(String.self, forKey: .icon)
        color = try container.decodeIfPresent(String.self, forKey: .color)
        template = try container.decodeIfPresent(TopicTemplate.self, forKey: .template)
        createdMs = try container.decode(Int64.self, forKey: .createdMs)
        modifiedMs = try container.decode(Int64.self, forKey: .modifiedMs)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        try container.encode(name, forKey: .name)
        try container.encodeIfPresent(parentID, forKey: .parentID)
        try container.encodeIfPresent(icon, forKey: .icon)
        try container.encodeIfPresent(color, forKey: .color)
        try container.encodeIfPresent(template, forKey: .template)
        try container.encode(createdMs, forKey: .createdMs)
        try container.encode(modifiedMs, forKey: .modifiedMs)
    }
}

public enum ItemContent: Equatable, Sendable {
    case note(NoteContent)
    case topic(TopicContent)

    public var type: ItemType {
        switch self {
        case .note: .note
        case .topic: .topic
        }
    }

    func encodedJSON() throws(VaultError) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            switch self {
            case .note(let note): return try encoder.encode(note)
            case .topic(let topic): return try encoder.encode(topic)
            }
        } catch {
            throw .invalidArgument("could not encode item: \(error)")
        }
    }

    static func decode(_ json: Data, type: ItemType) throws(VaultError) -> ItemContent {
        do {
            switch type {
            case .note: return .note(try JSONDecoder().decode(NoteContent.self, from: json))
            case .topic: return .topic(try JSONDecoder().decode(TopicContent.self, from: json))
            }
        } catch {
            throw .unsupportedFormat("item payload: \(error)")
        }
    }
}

/// A decrypted item as the app sees it: the newest content (draft if one
/// exists, otherwise the committed head).
public struct Item: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let type: ItemType
    public var content: ItemContent
    public let currentRevisionID: UUID
    public let hasUncommittedDraft: Bool

    public init(id: UUID, type: ItemType, content: ItemContent, currentRevisionID: UUID, hasUncommittedDraft: Bool) {
        self.id = id
        self.type = type
        self.content = content
        self.currentRevisionID = currentRevisionID
        self.hasUncommittedDraft = hasUncommittedDraft
    }

    public var note: NoteContent? { if case .note(let n) = content { n } else { nil } }
    public var topic: TopicContent? { if case .topic(let t) = content { t } else { nil } }
}

/// A deleted item that can still be restored, and when it was deleted.
public struct DeletedItem: Equatable, Sendable, Identifiable {
    public let item: Item
    public let deletedAt: HLCTimestamp

    public var id: UUID { item.id }
}

/// Metadata of one stored revision.
public struct RevisionInfo: Equatable, Sendable {
    public let revisionID: UUID
    public let parentRevisionID: UUID?
    public let deviceID: UUID
    public let hlc: HLCTimestamp
    public let committed: Bool
}
