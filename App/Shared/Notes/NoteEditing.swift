#if os(iOS) || os(macOS)
import AfterwordCore
import SwiftUI

/// A text view holding a note's Markdown.
@MainActor
protocol MarkdownTextView: AnyObject {
    var markdown: String { get }
    var selection: NSRange { get set }
    var hasCaret: Bool { get }
    func focus()
    /// Leaves a character still being composed (Japanese, Chinese) as it is.
    func endComposition()
    /// Replaces the text without reporting it as typing.
    func show(_ markdown: String)
    /// One edit that can be undone.
    func replace(_ range: NSRange, with text: String)
    /// Styles the Markdown again after a change.
    func restyle()
}

/// What differs between two texts, as one replacement that never goes through the middle of a character.
struct TextChange {
    let range: NSRange
    let replacement: String

    init?(from old: String, to new: String) {
        let (before, after) = (Array(old.utf16), Array(new.utf16))
        guard before != after, !before.isEmpty else { return nil }
        let start = zip(before, after).prefix { $0 == $1 }.count
        let end = zip(before.dropFirst(start).reversed(), after.dropFirst(start).reversed()).prefix { $0 == $1 }.count
        range = (old as NSString).rangeOfComposedCharacterSequences(for: NSRange(location: start, length: before.count - start - end))
        let length = after.count - (before.count - NSMaxRange(range)) - range.location
        guard length >= 0 else { return nil }
        replacement = (new as NSString).substring(with: NSRange(location: range.location, length: length))
    }

    /// Where a selection is after the change. One the change goes through becomes a caret.
    func moved(_ selection: NSRange) -> NSRange {
        if NSMaxRange(selection) <= range.location { return selection }
        let length = (replacement as NSString).length
        if selection.location >= NSMaxRange(range) {
            return NSRange(location: selection.location + length - range.length, length: selection.length)
        }
        return NSRange(location: min(selection.location, range.location + length), length: 0)
    }
}

/// Something offered while `#`, `[[` or `/` is typed.
struct EditorSuggestion: Identifiable, Equatable {
    enum Action: Equatable {
        case topic(UUID), newTopic(String), link(String), field(NoteFieldDefinition)
        case newField, subNote, checklist, heading, today, linkNote, attachPhoto, attachFile
    }

    let id: String
    let title: String
    let systemImage: String
    var color: Color = BinderPalette.tint
    let action: Action
}

/// Typing in the body of a page: what the formatting bar does, lists that go on by themselves, and suggestions.
@MainActor @Observable
final class NoteEditing {
    enum Format {
        case bold, italic, heading, checklist, bullet, numbered, indent, outdent, link, topic, command
    }

    let page: NotePage
    private(set) var suggestions: [EditorSuggestion] = []

    @ObservationIgnored weak var view: (any MarkdownTextView)?
    /// The text last shown or reported.
    @ObservationIgnored private var lastText = ""
    /// Where the `#`, `[[` or `/` being completed is.
    @ObservationIgnored private var token: NSRange?

    init(page: NotePage) { self.page = page }

    private var isSubNote: Bool { page.note.map { !page.model.binder.isTopLevel($0) } ?? false }
    var allowsTopics: Bool { !isSubNote }

    func attach(_ view: any MarkdownTextView) {
        self.view = view
        lastText = page.body
        view.show(lastText)
    }

    /// Shows the page's body if it changed other than by typing here: on another device, or in another program.
    func sync() {
        guard let view, page.body != lastText else { return }
        view.endComposition()
        let body = page.body
        let selection = view.selection
        let change = TextChange(from: view.markdown, to: body)
        lastText = body
        view.show(body)
        view.selection = change?.moved(selection) ?? NSRange(location: min(selection.location, (body as NSString).length), length: 0)
    }

    func textChanged() {
        guard let view else { return }
        view.restyle()
        let text = view.markdown
        if text != lastText {
            lastText = text
            page.setBody(text)
        }
        updateSuggestions()
    }

    /// Puts the caret in the body, with what the title pushed down there already in it.
    func focus(caret: Int) {
        sync()
        view?.focus()
        view?.selection = NSRange(location: caret, length: 0)
    }

    /// Return in a list goes on with it, or ends it on an empty item. False anywhere else.
    func insertNewline() -> Bool {
        guard let view, view.selection.length == 0 else { return false }
        let caret = view.selection.location
        let (line, before) = lineBeforeCaret(in: view)
        guard let marker = MarkdownListMarker(line: before) else { return false }
        if marker.isEmptyItem {
            view.replace(NSRange(location: line, length: caret - line), with: marker.indent)
        } else {
            view.replace(NSRange(location: caret, length: 0), with: "\n" + marker.indent + marker.next)
        }
        textChanged()
        return true
    }

    /// Tab in a list moves the item in or out. False anywhere else.
    func insertTab(isBackward: Bool) -> Bool {
        guard let view, MarkdownListMarker(line: lineBeforeCaret(in: view).text) != nil else { return false }
        format(isBackward ? .outdent : .indent)
        return true
    }

    private func lineBeforeCaret(in view: any MarkdownTextView) -> (start: Int, text: String) {
        let string = view.markdown as NSString
        let caret = view.selection.location
        let start = string.lineRange(for: NSRange(location: caret, length: 0)).location
        return (start, string.substring(with: NSRange(location: start, length: caret - start)))
    }

    // MARK: Formatting

    func format(_ format: Format) {
        guard let view else { return }
        switch format {
        case .bold: wrap("**", in: view)
        case .italic: wrap("*", in: view)
        case .heading: transformLines(in: view) { MarkdownListMarker.cycleHeading($1) }
        case .checklist: transformLines(in: view) { MarkdownListMarker.toggleChecklist($1) }
        case .bullet: transformLines(in: view) { MarkdownListMarker.toggleBullet($1) }
        case .numbered: transformLines(in: view) { MarkdownListMarker.toggleNumbered($1, number: $0 + 1) }
        case .indent: transformLines(in: view) { MarkdownListMarker.indent($1) }
        case .outdent: transformLines(in: view) { MarkdownListMarker.outdent($1) }
        case .link: insertTrigger("[[", in: view)
        case .topic: insertTrigger("#", in: view)
        case .command: insertTrigger("/", in: view)
        }
        Haptics.selection()
        textChanged()
    }

    /// Changes each line the selection touches, as one edit.
    private func transformLines(in view: any MarkdownTextView, _ transform: (Int, String) -> String) {
        let string = view.markdown as NSString
        let selection = view.selection
        var block = string.lineRange(for: selection)
        if block.length > 0, string.character(at: NSMaxRange(block) - 1) == 0x0A { block.length -= 1 }
        let lines = string.substring(with: block).components(separatedBy: "\n")
        let changed = lines.enumerated().map { transform($0.offset, $0.element) }.joined(separator: "\n")
        view.replace(block, with: changed)
        let length = (changed as NSString).length
        if selection.length == 0 {
            // The caret stays the same way from the end of its line.
            let fromEnd = NSMaxRange(block) - selection.location
            view.selection = NSRange(location: block.location + max(0, length - fromEnd), length: 0)
        } else {
            view.selection = NSRange(location: block.location, length: length)
        }
    }

    /// Puts `marker` around the selection, or takes it off.
    private func wrap(_ marker: String, in view: any MarkdownTextView) {
        let string = view.markdown as NSString
        let selection = view.selection, width = (marker as NSString).length
        guard selection.length > 0 else {
            view.replace(selection, with: marker + marker)
            view.selection = NSRange(location: selection.location + width, length: 0)
            return
        }
        let selected = string.substring(with: selection)
        if selected.hasPrefix(marker), selected.hasSuffix(marker), selection.length >= width * 2 {
            let inner = (selected as NSString).substring(with: NSRange(location: width, length: selection.length - width * 2))
            view.replace(selection, with: inner)
            view.selection = NSRange(location: selection.location, length: selection.length - width * 2)
            return
        }
        let outer = NSRange(location: selection.location - width, length: selection.length + width * 2)
        if outer.location >= 0, NSMaxRange(outer) <= string.length, string.substring(with: outer) == marker + selected + marker {
            view.replace(outer, with: selected)
            view.selection = NSRange(location: outer.location, length: selection.length)
            return
        }
        view.replace(selection, with: marker + selected + marker)
        view.selection = NSRange(location: selection.location + width, length: selection.length)
    }

    /// Types what brings up suggestions, with the space or new line it needs before it.
    private func insertTrigger(_ trigger: String, in view: any MarkdownTextView) {
        let selection = view.selection
        var prefix = ""
        if selection.location > 0 {
            let previous = (view.markdown as NSString).character(at: selection.location - 1)
            if previous != 0x0A { prefix = trigger == "/" ? "\n" : previous == 0x20 ? "" : " " }
        }
        view.replace(selection, with: prefix + trigger)
        view.selection = NSRange(location: selection.location + (prefix + trigger as NSString).length, length: 0)
    }

    // MARK: Suggestions

    func updateSuggestions() {
        var found: [EditorSuggestion] = []
        token = nil
        if let view, view.hasCaret, view.selection.length == 0 {
            let (line, before) = lineBeforeCaret(in: view)
            if let match = MarkdownToken.find(in: before, allowsTopics: allowsTopics) {
                token = NSRange(location: line + match.offset, length: view.selection.location - line - match.offset)
                found = suggestions(for: match)
            }
        }
        if found != suggestions { suggestions = found }
    }

    private func suggestions(for match: MarkdownToken.Match) -> [EditorSuggestion] {
        let binder = page.model.binder
        let typed = match.query.trimmingCharacters(in: .whitespaces)
        func adding(_ suggestion: EditorSuggestion, to found: [EditorSuggestion]) -> [EditorSuggestion] {
            typed.isEmpty || found.contains { $0.title.caseInsensitiveCompare(typed) == .orderedSame } ? found : found + [suggestion]
        }
        switch match.kind {
        case .topic:
            let topics = binder.topicSuggestions(match.query).map {
                EditorSuggestion(
                    id: $0.id.uuidString, title: binder.topicPath($0.id), systemImage: TopicStyle.icon($0.icon),
                    color: TopicStyle.color($0.color), action: .topic($0.id)
                )
            }
            return adding(EditorSuggestion(id: "new-topic", title: "New Topic “\(typed)”", systemImage: "plus", action: .newTopic(typed)), to: topics)
        case .link:
            let notes = binder.linkSuggestions(match.query, excluding: page.noteID).map {
                EditorSuggestion(id: $0.id.uuidString, title: $0.title, systemImage: "doc.text", action: .link($0.title))
            }
            return adding(EditorSuggestion(id: "new-note", title: "New Note “\(typed)”", systemImage: "plus", action: .link(typed)), to: notes)
        case .command:
            let wanted = NoteSearchQuery.normalize(match.query)
            return commands.filter { wanted.isEmpty || NoteSearchQuery.normalize($0.title).contains(wanted) }
        }
    }

    private var commands: [EditorSuggestion] {
        guard let note = page.note else { return [] }
        let binder = page.model.binder
        let fields = binder.suggestedFields(for: note).filter { note.manifest.field($0.id) == nil }.map {
            EditorSuggestion(id: $0.id.uuidString, title: $0.name, systemImage: NoteFieldFormat.icon($0.type), action: .field($0))
        }
        var commands: [(String, String, EditorSuggestion.Action)] = [
            ("Checklist", "checklist", .checklist), ("Heading", "textformat.size", .heading), ("Today’s Date", "calendar", .today),
            ("Link to Note", "link", .linkNote), ("New Field", "list.bullet.rectangle", .newField),
            ("Attach Photo", "photo.on.rectangle", .attachPhoto), ("Attach File", "paperclip", .attachFile),
        ]
        if !isSubNote { commands.append(("Add to \(binder.entryTemplate(forParent: note).label)", "plus.square.on.square", .subNote)) }
        return fields + commands.map { EditorSuggestion(id: $0.0, title: $0.0, systemImage: $0.1, action: $0.2) }
    }

    /// Puts a suggestion in place of what was typed for it, and does what it says.
    func choose(_ suggestion: EditorSuggestion) {
        guard let view, let token else { return }
        Haptics.selection()
        func put(_ text: String, at range: NSRange) {
            view.replace(range, with: text)
            view.selection = NSRange(location: range.location + (text as NSString).length, length: 0)
        }
        switch suggestion.action {
        case .link(let title): put("[[\(title)]]", at: token)
        case .linkNote: put("[[", at: token)
        case .today: put(Date.now.formatted(date: .abbreviated, time: .omitted), at: token)
        case .checklist, .heading:
            put("", at: token)
            format(suggestion.action == .heading ? .heading : .checklist)
        case .topic, .newTopic, .field, .newField, .subNote, .attachPhoto, .attachFile:
            // The space before it goes too, at the end of a line.
            let string = view.markdown as NSString
            let endsLine = NSMaxRange(token) == string.length || string.character(at: NSMaxRange(token)) == 0x0A
            let hasSpace = token.location > 0 && string.character(at: token.location - 1) == 0x20
            put("", at: endsLine && hasSpace ? NSRange(location: token.location - 1, length: token.length + 1) : token)
        }
        textChanged()
        perform(suggestion.action)
    }

    private func perform(_ action: EditorSuggestion.Action) {
        switch action {
        case .topic(let id): page.model.addTopic(id, to: page.noteID)
        case .newTopic(let name):
            if let id = page.model.createTopic(NoteTopic(name: name, icon: "number", color: "blue")) { page.model.addTopic(id, to: page.noteID) }
        case .field(let field): page.add(field)
        case .newField: page.isAddingField = true
        case .subNote: page.isAddingSubNote = true
        case .attachPhoto: page.picker = .photos
        case .attachFile: page.picker = .files
        case .link, .linkNote, .today, .checklist, .heading: break
        }
    }
}

/// Formatting, and suggestions in its place while there are any: over the keyboard on iPhone, under the page on the Mac.
struct EditorBar: View {
    let editing: NoteEditing
    /// Puts the keyboard away.
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: editing.suggestions.isEmpty ? 2 : 6) {
                    if editing.suggestions.isEmpty { formats } else { suggestions }
                }
                .padding(.horizontal, 6)
            }
            if editing.suggestions.isEmpty, let dismiss {
                divider
                button("keyboard.chevron.compact.down", "Hide Keyboard", action: dismiss).padding(.trailing, 4)
            }
        }
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    #if os(iOS)
    static let height: CGFloat = 44
    private static let buttonSize: CGFloat = 38
    private static let symbolSize: CGFloat = 16
    #else
    static let height: CGFloat = 34
    private static let buttonSize: CGFloat = 28
    private static let symbolSize: CGFloat = 13
    #endif

    private var suggestions: some View {
        ForEach(editing.suggestions) { suggestion in
            Button { editing.choose(suggestion) } label: {
                Label { Text(suggestion.title).lineLimit(1) } icon: { Image(systemName: suggestion.systemImage).foregroundStyle(suggestion.color) }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(BinderPalette.fill, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("suggestion-\(suggestion.title)")
        }
    }

    @ViewBuilder
    private var formats: some View {
        button("bold", "Bold", .bold)
        button("italic", "Italic", .italic)
        button("textformat.size", "Heading", .heading)
        divider
        button("checklist", "Checklist", .checklist)
        button("list.bullet", "Bulleted List", .bullet)
        button("list.number", "Numbered List", .numbered)
        button("increase.indent", "Indent", .indent)
        button("decrease.indent", "Outdent", .outdent)
        divider
        Menu { AddAttachmentButtons { editing.page.picker = $0 } } label: { symbol("paperclip") }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Attach")
        button("link", "Link to Note", .link)
        if editing.allowsTopics { button("number", "Add Topic", .topic) }
        button("slash.circle", "Commands", .command)
    }

    private var divider: some View {
        Rectangle().fill(BinderPalette.separator).frame(width: 0.5, height: 20).padding(.horizontal, 4)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: Self.symbolSize))
            .foregroundStyle(.primary)
            .frame(width: Self.buttonSize, height: Self.buttonSize)
            .contentShape(Rectangle())
    }

    private func button(_ name: String, _ label: String, _ format: NoteEditing.Format) -> some View {
        button(name, label) { editing.format(format) }
    }

    private func button(_ name: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { symbol(name) }.buttonStyle(.plain).accessibilityLabel(label).help(label)
    }
}
#endif
