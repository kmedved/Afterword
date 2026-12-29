import Foundation

public enum NoteFilter: Hashable, Sendable {
    case all
    /// Quick notes: in no topic.
    case unfiled
    case topic(UUID)
}

/// How a list of notes is ordered.
public enum NoteSort: Hashable, Sendable {
    case modified, created, title
    /// By a field's value. Notes without one go last.
    case field(UUID)
}

/// A one-tap filter on a field.
public enum NoteFieldFilter: Hashable, Sendable {
    case ratingAtLeast(UUID, Int)
    case isYes(UUID)
    case isNo(UUID)
    case equals(UUID, String)
    case numberAtLeast(UUID, Decimal)
    case numberAtMost(UUID, Decimal)
    /// On or after a `YYYY-MM-DD` day.
    case dateOnOrAfter(UUID, String)
    case hasValue(UUID)
    case noValue(UUID)

    public var fieldID: UUID {
        switch self {
        case .ratingAtLeast(let id, _), .isYes(let id), .isNo(let id), .equals(let id, _), .numberAtLeast(let id, _),
             .numberAtMost(let id, _), .dateOnOrAfter(let id, _), .hasValue(let id), .noValue(let id): id
        }
    }

    public func matches(_ note: StoredNote) -> Bool {
        let value = note.manifest.field(fieldID)?.data
        return switch (self, value) {
        case (.noValue, let value): value == nil
        case (_, nil): false
        case (.hasValue, _): true
        case (.ratingAtLeast(_, let minimum), .rating(let stars)?): stars >= minimum
        case (.isYes, .bool(let yes)?): yes
        case (.isNo, .bool(let yes)?): !yes
        case (.equals(_, let option), .select(let chosen)?): chosen == option
        case (.numberAtLeast(_, let minimum), .number(let text)?): (NoteFieldFormat.decimal(text) ?? 0) >= minimum
        case (.numberAtMost(_, let maximum), .number(let text)?): (NoteFieldFormat.decimal(text) ?? 0) <= maximum
        case (.dateOnOrAfter(_, let day), .date(let text)?): text >= day
        default: false
        }
    }
}

/// The live notes and topics, and how they hang together: what lists, search, links and the CLI read.
public struct NoteBinder: Sendable, Equatable {
    public private(set) var notes: [UUID: StoredNote] = [:]
    public var topics: [UUID: NoteTopic] = [:]
    /// Sub-notes by parent.
    private var children: [UUID: Set<UUID>] = [:]

    public init(notes: some Sequence<StoredNote> = [], topics: some Sequence<NoteTopic> = []) {
        for note in notes { update(note) }
        self.topics = Dictionary(topics.map { ($0.id, $0) }) { $1 }
    }

    public mutating func update(_ note: StoredNote) {
        let old = notes.updateValue(note, forKey: note.id)
        guard old?.parentID != note.parentID else { return }
        if let parent = old?.parentID { children[parent]?.remove(note.id) }
        if let parent = note.parentID { children[parent, default: []].insert(note.id) }
    }

    public mutating func remove(_ id: UUID) {
        if let parent = notes.removeValue(forKey: id)?.parentID { children[parent]?.remove(id) }
    }

    // MARK: Topics

    public var sortedTopics: [NoteTopic] {
        topics.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    /// Topics directly under `parent`, nil for the top level.
    public func childTopics(of parent: UUID?) -> [NoteTopic] { sortedTopics.filter { self.parent(of: $0) == parent } }

    /// The topic it is in. Nil at the top level, and when that topic is missing. Two devices can each put one topic in the
    /// other: the first of such a circle, by ID, counts as top level, so none of them is ever hidden.
    private func parent(of topic: NoteTopic) -> UUID? {
        guard let parent = topic.parentID, topics[parent] != nil else { return nil }
        var circle = [topic.id]
        var next: UUID? = parent
        while let id = next, let above = topics[id] {
            if id == topic.id { return circle.allSatisfy { $0.uuidString >= topic.id.uuidString } ? nil : parent }
            guard !circle.contains(id) else { break }
            circle.append(id)
            next = above.parentID
        }
        return parent
    }

    /// The topic and those above it, from the top.
    public func topicLineage(_ id: UUID) -> [NoteTopic] {
        var lineage: [NoteTopic] = []
        var next: UUID? = id
        while let topic = next.flatMap({ topics[$0] }), !lineage.contains(where: { $0.id == topic.id }) {
            lineage.insert(topic, at: 0)
            next = parent(of: topic)
        }
        return lineage
    }

    /// "Investments › Merger Arb".
    public func topicPath(_ id: UUID) -> String { topicLineage(id).map(\.name).joined(separator: " › ") }

    /// The topic and everything nested under it.
    public func topicAndDescendants(_ id: UUID) -> Set<UUID> {
        var result: Set<UUID> = [id]
        var frontier = [id]
        while let next = frontier.popLast() {
            for child in topics.values where parent(of: child) == next && result.insert(child.id).inserted { frontier.append(child.id) }
        }
        return result
    }

    // MARK: Notes

    /// Shown in lists of its own: not a sub-note, or one whose parent is missing, so it is never hidden.
    public func isTopLevel(_ note: StoredNote) -> Bool { note.parentID.flatMap { notes[$0] } == nil }

    /// A note's topics. A sub-note uses its parent's.
    public func effectiveTopicIDs(_ note: StoredNote) -> [UUID] {
        (note.parentID.flatMap { notes[$0] } ?? note).topicIDs.filter { topics[$0] != nil }
    }

    public func subNoteCount(_ id: UUID) -> Int { children[id]?.count ?? 0 }

    public func subNotes(of id: UUID) -> [StoredNote] {
        (children[id] ?? []).compactMap { notes[$0] }.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    /// Top-level notes in a list.
    public func notes(
        _ filter: NoteFilter, matching query: String = "", sort: NoteSort = .modified, ascending: Bool = false,
        fieldFilters: [NoteFieldFilter] = []
    ) -> [StoredNote] {
        let candidates = notes.values.filter { note in
            guard isTopLevel(note) else { return false }
            return switch filter {
            case .all: true
            case .unfiled: effectiveTopicIDs(note).isEmpty
            case .topic(let id): effectiveTopicIDs(note).contains(id)
            }
        }
        return refine(candidates, query: query, sort: sort, ascending: ascending, fieldFilters: fieldFilters)
    }

    /// Sub-notes of the notes in a topic.
    public func entries(
        inTopic topicID: UUID, matching query: String = "", sort: NoteSort = .modified, ascending: Bool = false,
        fieldFilters: [NoteFieldFilter] = []
    ) -> [StoredNote] {
        let candidates = notes.values.filter { !isTopLevel($0) && effectiveTopicIDs($0).contains(topicID) }
        return refine(candidates, query: query, sort: sort, ascending: ascending, fieldFilters: fieldFilters)
    }

    /// Every note and sub-note that matches, newest first.
    public func search(_ query: String) -> [StoredNote] {
        refine(Array(notes.values), query: query, sort: .modified, ascending: false, fieldFilters: [])
    }

    public func parseSearch(_ text: String) -> NoteSearchQuery {
        let used = notes.values.flatMap { $0.fields.map(\.name) }
        let suggested = topics.values.compactMap(\.template).flatMap { ($0.noteFields + $0.entryFields).map(\.name) }
        return NoteSearchQuery(
            text, knownFields: Set((used + suggested).map(NoteSearchQuery.normalize)),
            knownTopics: topics.values.map { NoteSearchQuery.normalize($0.name) }
        )
    }

    private func refine(
        _ candidates: [StoredNote], query: String, sort: NoteSort, ascending: Bool, fieldFilters: [NoteFieldFilter]
    ) -> [StoredNote] {
        let search = query.trimmingCharacters(in: .whitespaces).isEmpty ? NoteSearchQuery("") : parseSearch(query)
        let filtered = candidates.filter { note in
            guard fieldFilters.allSatisfy({ $0.matches(note) }) else { return false }
            guard !search.isEmpty else { return true }
            let topicNames = search.topics.isEmpty ? [] : effectiveTopicIDs(note).flatMap(topicLineage).map { NoteSearchQuery.normalize($0.name) }
            return search.matches(note, topicNames: topicNames)
        }
        return filtered.sorted { left, right in
            if left.isPinned != right.isPinned { return left.isPinned }
            // Nil for a tie. Descending is the default, which for titles reads A to Z.
            let isBefore: Bool?
            switch sort {
            case .modified: isBefore = left.modifiedAt == right.modifiedAt ? nil : left.modifiedAt < right.modifiedAt
            case .created: isBefore = left.createdAt == right.createdAt ? nil : left.createdAt < right.createdAt
            case .title:
                let order = left.title.localizedStandardCompare(right.title)
                isBefore = order == .orderedSame ? nil : order == .orderedDescending
            case .field(let id):
                switch (left.manifest.field(id)?.data.sortKey, right.manifest.field(id)?.data.sortKey) {
                case (nil, nil): isBefore = nil
                case (nil, _): return false
                case (_, nil): return true
                case (let a?, let b?): isBefore = a == b ? nil : a < b
                }
            }
            return isBefore.map { ascending ? $0 : !$0 } ?? (left.id.uuidString < right.id.uuidString)
        }
    }

    // MARK: Links

    /// The note `[[title]]` leads to: one with that title, a note before a sub-note, then the newest.
    public func note(titled title: String) -> StoredNote? {
        let wanted = title.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return nil }
        return notes.values
            .filter { $0.title.compare(wanted, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
            .max { left, right in
                let (l, r) = (isTopLevel(left), isTopLevel(right))
                return l == r ? left.modifiedAt < right.modifiedAt : r
            }
    }

    /// Notes that link to this one with `[[Its Title]]`.
    public func backlinks(to id: UUID) -> [StoredNote] {
        guard let title = notes[id]?.title, !title.isEmpty else { return [] }
        return newest { $0.id != id && $0.text.range(of: "[[\(title)]]", options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// Notes whose title has `query` in it, for `[[` suggestions.
    public func linkSuggestions(_ query: String, excluding id: UUID?, limit: Int = 12) -> [StoredNote] {
        let wanted = query.trimmingCharacters(in: .whitespaces)
        return Array(newest { note in
            guard note.id != id, !note.title.isEmpty else { return false }
            return wanted.isEmpty || note.title.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }.prefix(limit))
    }

    private func newest(where isIncluded: (StoredNote) -> Bool) -> [StoredNote] {
        notes.values.filter(isIncluded).sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Topics for `#` suggestions: names that start with `query`, then those with it further in.
    public func topicSuggestions(_ query: String, limit: Int = 12) -> [NoteTopic] {
        let wanted = NoteSearchQuery.normalize(query)
        let named = sortedTopics.map { (topic: $0, name: NoteSearchQuery.normalize($0.name)) }
        let first = named.filter { wanted.isEmpty || $0.name.hasPrefix(wanted) }
        let rest = named.filter { !wanted.isEmpty && !$0.name.hasPrefix(wanted) && $0.name.contains(wanted) }
        return Array((first + rest).map(\.topic).prefix(limit))
    }

    // MARK: Templates

    /// Fields suggested for a note: those of its topics, or for a sub-note, the entry fields of its parent's topics.
    public func suggestedFields(for note: StoredNote) -> [NoteFieldDefinition] {
        let isEntry = !isTopLevel(note)
        var seen: Set<UUID> = []
        return effectiveTopicIDs(note).compactMap { topics[$0]?.template }
            .flatMap { isEntry ? $0.entryFields : $0.noteFields }
            .filter { seen.insert($0.id).inserted }
    }

    /// What sub-notes of this note are called and the fields they get. `isDefined` when a topic says.
    public func entryTemplate(forParent note: StoredNote) -> (label: String, fields: [NoteFieldDefinition], isDefined: Bool) {
        for template in effectiveTopicIDs(note).compactMap({ topics[$0]?.template }) {
            let label = template.entryLabel?.trimmingCharacters(in: .whitespaces) ?? ""
            if !label.isEmpty || !template.entryFields.isEmpty {
                return (label.isEmpty ? "Sub-notes" : label, template.entryFields, true)
            }
        }
        return ("Sub-notes", [], false)
    }
}
