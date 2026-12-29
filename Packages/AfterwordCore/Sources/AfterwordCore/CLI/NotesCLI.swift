import Foundation

/// `afterword notes`: the only commands that write. They change the same files the app does, under the same locks, and
/// tell a running app to look.
extension AfterwordCLI {
    static func runNotes(rootURL: URL, flags: ParsedFlags, standardInput: () -> String) -> Output {
        let action = flags.positionals.first?.lowercased() ?? "list"
        let arguments = Array(flags.positionals.dropFirst())
        let repository = NoteRepository(rootURL: rootURL)
        do {
            // Notes in Recently Deleted join the rest only when asked for, so a topic or a title never leads to one.
            let binder = try NoteBinder(notes: repository.listNotes(includeTrashed: flags.includeTrash), topics: repository.listTopics())
            switch action {
            case "list", "ls":
                return try listNotes(binder.notes(.all), in: binder, repository, flags)
            case "search":
                let query = arguments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else { throw CLIError(message: "`notes search` requires a query string.") }
                return try listNotes(binder.search(query), in: binder, repository, flags, query: binder.parseSearch(query))
            case "show":
                guard let target = arguments.first else { throw CLIError(message: "`notes show` requires a note's ID, prefix or title, or `latest`.") }
                return show(try find(target, in: binder), in: binder, repository, asJSON: flags.asJSON)
            case "create":
                guard let title = arguments.first?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
                    throw CLIError(message: "`notes create` requires a title.")
                }
                let body = text(arguments.dropFirst(), standardInput)
                var manifest = NoteManifest()
                manifest.topicIDs = try flags.topic.map { [try topic($0, in: binder).id] } ?? []
                let note = try repository.create(StoredNote(manifest: manifest, text: NoteText.join(title: title, body: body)))
                return changed(note, "Created", in: binder, repository, asJSON: flags.asJSON)
            case "append":
                guard let target = arguments.first else { throw CLIError(message: "`notes append` requires a note's ID, prefix or title, or `latest`.") }
                let addition = text(arguments.dropFirst(), standardInput)
                guard !addition.isEmpty else { throw CLIError(message: "`notes append` requires text to add, or - to read it from standard input.") }
                let note = try repository.append(addition, to: find(target, in: binder).id)
                return changed(note, "Added to", in: binder, repository, asJSON: flags.asJSON)
            default:
                throw CLIError(message: "unknown notes subcommand '\(action)'. Expected list, search, show, create or append.")
            }
        } catch let error as CLIError {
            return Output(exitCode: 2, stderr: "error: \(error.message)\n")
        } catch {
            return Output(exitCode: 1, stderr: "error: \(error)\n")
        }
    }

    private static func text(_ arguments: ArraySlice<String>, _ standardInput: () -> String) -> String {
        let text = Array(arguments) == ["-"] ? standardInput() : arguments.joined(separator: " ")
        return text.trimmingCharacters(in: .newlines)
    }

    private static func find(_ target: String, in binder: NoteBinder) throws -> StoredNote {
        if target.lowercased() == "latest", let latest = binder.notes.values.max(by: { $0.modifiedAt < $1.modifiedAt }) { return latest }
        if let titled = binder.note(titled: target) { return titled }
        let matches = binder.notes.values.filter { $0.id.uuidString.lowercased().hasPrefix(target.lowercased()) }
        guard let match = matches.first else { throw CLIError(message: "no note matching '\(target)'.") }
        guard matches.count == 1 else {
            throw CLIError(message: "ambiguous prefix '\(target)' matches \(matches.count) notes (\(matches.prefix(5).map { shortID($0.id) }.joined(separator: ", "))).")
        }
        return match
    }

    /// By name, or by path ("Investments › Merger Arb", also with ">" or "/").
    private static func topic(_ name: String, in binder: NoteBinder) throws -> NoteTopic {
        let wanted = NoteSearchQuery.normalize(name)
        let matches = binder.sortedTopics.filter {
            [NoteSearchQuery.normalize($0.name), NoteSearchQuery.normalize(binder.topicPath($0.id))].contains(wanted)
        }
        guard let match = matches.first else {
            let known = binder.sortedTopics.map { binder.topicPath($0.id) }
            throw CLIError(message: "no topic named '\(name)'." + (known.isEmpty ? "" : " Topics: \(known.joined(separator: ", "))."))
        }
        guard matches.count == 1 else {
            throw CLIError(message: "'\(name)' is more than one topic: \(matches.map { binder.topicPath($0.id) }.joined(separator: ", ")).")
        }
        return match
    }

    // MARK: - Output

    private struct NoteFields: Encodable {
        struct Attachment: Encodable {
            let filename: String
            let contentType: String
            let byteCount: Int64
            /// Nil when the file isn't on this Mac.
            let path: String?
        }
        struct Field: Encodable {
            let name: String
            let value: String
        }

        let id: UUID
        let shortId: String
        let title: String
        let createdAt: Date
        let modifiedAt: Date
        let topics: [String]
        let pinned: Bool
        let isTrashed: Bool
        let parentId: UUID?
        let recordingId: UUID?
        let fields: [Field]
        let attachments: [Attachment]
        let path: String

        init(_ note: StoredNote, in binder: NoteBinder, _ layout: NoteStoreLayout) {
            id = note.id
            shortId = shortID(note.id)
            title = note.title
            createdAt = note.createdAt
            modifiedAt = note.modifiedAt
            topics = binder.effectiveTopicIDs(note).map(binder.topicPath)
            pinned = note.isPinned
            isTrashed = note.manifest.isTrashed
            parentId = note.parentID
            recordingId = note.manifest.recordingID
            fields = note.fields.map { Field(name: $0.name, value: $0.data.displayText) }
            attachments = note.attachments.map {
                Attachment(
                    filename: $0.filename, contentType: $0.contentType, byteCount: $0.byteCount,
                    path: note.localAttachmentIDs.contains($0.id) ? layout.attachmentURL($0, of: note.id).path : nil
                )
            }
            path = layout.textURL(for: note.id).path
        }
    }

    private struct ListedNote: Encodable { let preview: String }
    private struct ShownNote: Encodable { let text: String }

    private static func listNotes(
        _ notes: [StoredNote], in binder: NoteBinder, _ repository: NoteRepository, _ flags: ParsedFlags, query: NoteSearchQuery? = nil
    ) throws -> Output {
        let topics = try flags.topic.map { binder.topicAndDescendants(try topic($0, in: binder).id) }
        let listed = notes.filter { note in
            (topics.map { !$0.isDisjoint(with: binder.effectiveTopicIDs(note)) } ?? true)
                && (flags.sinceDate.map { note.modifiedAt >= $0 } ?? true)
        }.prefix(flags.limit ?? .max)
        func preview(_ note: StoredNote) -> String { String((query?.snippet(of: note.text) ?? note.preview).prefix(160)) }
        if flags.asJSON {
            return encodeJSON(listed.map { JSONFields(NoteFields($0, in: binder, repository.layout), ListedNote(preview: preview($0))) })
        }
        guard !listed.isEmpty else { return Output(exitCode: 0, stdout: "No matching notes.\n") }
        let lines = listed.map { note -> String in
            let topics = binder.effectiveTopicIDs(note).map(binder.topicPath).joined(separator: ", ")
            let line = "\(shortID(note.id))  \(formatDate(note.modifiedAt))  \(note.title.isEmpty ? "Untitled" : note.title)"
                + (topics.isEmpty ? "" : "  [\(topics)]") + (note.manifest.isTrashed ? " [Recently Deleted]" : "")
            let text = query == nil ? "" : preview(note)
            return text.isEmpty ? line : line + "\n  " + text
        }
        return Output(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n")
    }

    private static func show(_ note: StoredNote, in binder: NoteBinder, _ repository: NoteRepository, asJSON: Bool) -> Output {
        let described = NoteFields(note, in: binder, repository.layout)
        if asJSON { return encodeJSON(JSONFields(described, ShownNote(text: note.text))) }
        var details: [String] = []
        if !described.topics.isEmpty { details.append("Topics: " + described.topics.joined(separator: ", ")) }
        details += note.fields.map { "\($0.name): \($0.data.displayText)" }
        details += binder.subNotes(of: note.id).map { "Sub-note: \(shortID($0.id))  \($0.title)" }
        details += described.attachments.map { "Attachment: \($0.filename) (\($0.path ?? "not on this Mac"))" }
        return Output(exitCode: 0, stdout: note.text + "\n" + (details.isEmpty ? "" : "\n---\n" + details.joined(separator: "\n") + "\n"))
    }

    private static func changed(
        _ note: StoredNote, _ verb: String, in binder: NoteBinder, _ repository: NoteRepository, asJSON: Bool
    ) -> Output {
        // The note is saved either way: without the signal, the app finds it the next time it opens or comes forward.
        try? repository.signalChange()
        if asJSON { return encodeJSON(JSONFields(NoteFields(note, in: binder, repository.layout), ShownNote(text: note.text))) }
        return Output(exitCode: 0, stdout: "\(verb) \(shortID(note.id))  \(note.title)\n")
    }
}
