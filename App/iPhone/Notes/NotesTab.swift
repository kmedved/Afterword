#if os(iOS)
import AfterwordCore
import AfterwordKeyboardKit
import SwiftUI

/// Afterword's two tabs. What isn't about one of them, such as models and dictations kept to try again, is looked
/// after here, whichever is showing.
struct iPhoneTabsView: View {
    private enum Page { case recordings, notes }

    let store: AfterwordStore
    @State private var page = Page.recordings

    var body: some View {
        TabView(selection: $page) {
            Tab("Recordings", systemImage: store.capture.isRecording ? "record.circle" : "waveform", value: Page.recordings) { iPhoneRootView(store: store) }
            Tab("Notes", systemImage: "note.text", value: Page.notes) { NotesTab(store: store, notes: store.notes) }
        }
        .tint(libraryTint)
        .privateSection(store.privateSection, isInside: false)
        // From here, not from the row that opens it: a list makes its rows anew, and the screens over it with them.
        .fullScreenCover(isPresented: Binding(
            get: { store.privateSection.openPage != nil }, set: { if !$0 { store.privateSection.openPage = nil } }
        )) {
            PrivateTabs(section: store.privateSection, page: store.privateSection.openPage ?? .recordings)
        }
        .onChange(of: store.keyboardSetupRequested || store.keyboardHandoffRequested, initial: true) { _, requested in
            // Its notices and its setup sheet are over the recordings.
            if requested { page = .recordings }
        }
        .onChange(of: store.recordingToShow) { _, id in
            if id != nil { page = .recordings }
        }
        // A recording started from outside the app: its clock and Stop button are there.
        .onChange(of: store.quickCaptureStarts) { page = .recordings }
        .onChange(of: store.notes.noteToShow) { _, id in
            if id != nil { page = .notes }
        }
        // Smart context autocorrect's typing model downloads by itself on Wi-Fi (the keyboard
        // never downloads anything); checked at launch and each time Afterword comes forward.
        .task { TypingModelDownload.shared.startAutomaticallyIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            TypingModelDownload.shared.startAutomaticallyIfNeeded()
            store.dictationSession?.recovery.resume()
        }
    }
}

// MARK: - Navigation

enum NotesRoute: Hashable {
    case list(NoteFilter)
    case page(UUID)
    case recentlyDeleted

    var pageID: UUID? {
        if case .page(let id) = self { id } else { nil }
    }
}

private extension [NotesRoute] {
    var lists: [NotesRoute] { filter { $0.pageID == nil } }
    var pages: [NotesRoute] { filter { $0.pageID != nil } }
}

/// Where lists and pages are, and how to get to them.
///
/// A narrow window has one stack. A window wide and tall enough (iPhone Duo held open sideways) has two columns: lists on
/// the left, the open page on the right. Both use the same `path`, kept as lists followed by pages, so folding the phone
/// keeps what is open.
@MainActor @Observable
final class NotesNavigator {
    var path: [NotesRoute] = []
    var isSplit = false {
        didSet { if isSplit { path = path.lists + path.pages } }
    }
    var columns = NavigationSplitViewVisibility.all

    /// The page beside the list.
    var sidePage: UUID? { isSplit ? path.pages.first?.pageID : nil }

    /// From a list: on top of it, or in place of the page beside it.
    func open(_ id: UUID) { path = (isSplit ? path.lists : path) + [.page(id)] }

    /// From a page: on top of it, or back to it if it is right under this one.
    func push(_ id: UUID) {
        if path.dropLast().last == .page(id) { path.removeLast() } else { path.append(.page(id)) }
    }

    func openTopic(_ id: UUID) {
        let route = NotesRoute.list(.topic(id))
        guard isSplit else { return path.append(route) }
        path = path.lists + (path.lists.last == route ? [] : [route]) + path.pages
        columns = .all
    }

    /// The left column. A page that ends up here opens on the right instead.
    var listPath: [NotesRoute] {
        get { path.lists }
        set { path = newValue.lists + (newValue.pages.last.map { [$0] } ?? path.pages) }
    }

    /// The right column: what is on top of its first page.
    var pagesOnTop: [NotesRoute] {
        get { Array(path.pages.dropFirst()) }
        set { path = path.lists + path.pages.prefix(1) + newValue.pages }
    }
}

struct NotesTab: View {
    let store: AfterwordStore
    let notes: NotesStore
    /// Leaves the Private section, whose notes these then are.
    var close: (() -> Void)?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var navigator = NotesNavigator()
    @State private var width: CGFloat = 0

    var body: some View {
        @Bindable var navigator = navigator
        let isSplit = horizontalSizeClass == .regular && verticalSizeClass == .regular && width >= 800
        Group {
            if isSplit {
                NavigationSplitView(columnVisibility: $navigator.columns) {
                    stack($navigator.listPath).navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 420)
                } detail: {
                    NavigationStack(path: $navigator.pagesOnTop) {
                        Group {
                            if let id = navigator.sidePage {
                                NotePageScreen(store: store, id: id).id(id)
                            } else {
                                ContentUnavailableView("No Page Open", systemImage: "doc.text", description: Text("Choose a page, or start a new one."))
                            }
                        }
                        .navigationDestination(for: NotesRoute.self, destination: screen)
                    }
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                stack($navigator.path)
            }
        }
        .environment(notes)
        .environment(navigator)
        .onGeometryChange(for: CGFloat.self) { $0.size.width + $0.safeAreaInsets.leading + $0.safeAreaInsets.trailing } action: { width = $0 }
        .onChange(of: isSplit, initial: true) { navigator.isSplit = isSplit }
        .onChange(of: notes.binder.notes.count) {
            // A deleted page can't be gone back to.
            navigator.path.removeAll { $0.pageID.map { notes.note($0) == nil } ?? false }
        }
        .onChange(of: notes.noteToShow, initial: true) { _, id in
            guard let id else { return }
            notes.noteToShow = nil
            navigator.open(id)
        }
        .notesAlert(notes)
    }

    private func stack(_ path: Binding<[NotesRoute]>) -> some View {
        NavigationStack(path: path) {
            BinderScreen(store: store, close: close).navigationDestination(for: NotesRoute.self, destination: screen)
        }
    }

    @ViewBuilder
    private func screen(_ route: NotesRoute) -> some View {
        switch route {
        case .list(let filter): NotesListScreen(store: store, filter: filter)
        case .page(let id): NotePageScreen(store: store, id: id)
        case .recentlyDeleted: DeletedNotesList().navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// A row that opens a page: a link on one stack, a button when the page shows beside the list.
struct PageLink<Label: View>: View {
    @Environment(NotesNavigator.self) private var navigator
    let id: UUID
    @ViewBuilder let label: Label

    var body: some View {
        if navigator.isSplit {
            Button { navigator.open(id) } label: { label.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
                .buttonStyle(.plain)
        } else {
            NavigationLink(value: NotesRoute.page(id)) { label }.navigationLinkIndicatorVisibility(.hidden)
        }
    }
}

extension View {
    /// A row on the binder's canvas, with no line under it.
    func binderRow(_ insets: EdgeInsets = EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16), selected: Bool = false) -> some View {
        listRowInsets(insets).listRowSeparator(.hidden).listRowBackground(BinderPalette.pageRow(selected: selected))
    }

    func binderList() -> some View {
        listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(BinderPalette.listCanvas.ignoresSafeArea())
            .environment(\.defaultMinListRowHeight, 40)
            // The New Note button is over the end of the list.
            .contentMargins(.bottom, 88, for: .scrollContent)
    }

    /// The line under a screen's title, from iOS 26 on.
    @ViewBuilder
    func notesSubtitle(_ text: String) -> some View {
        if #available(iOS 26.0, *) { navigationSubtitle(text) } else { self }
    }

    func notesSearch(_ query: Binding<String>, prompt: String) -> some View {
        searchable(text: query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(prompt))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
    }
}

/// A label over rows.
struct BinderHeading: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .binderRow(EdgeInsets(top: 10, leading: 16, bottom: 4, trailing: 16))
    }
}

/// A note's row, with what a swipe and a long press offer.
struct NoteLink: View {
    @Environment(NotesNavigator.self) private var navigator
    let note: StoredNote
    var showsContext = false
    var highlight: [String] = []
    @Binding var deleting: UUID?

    var body: some View {
        PageLink(id: note.id) { NoteRow(note: note, showsContext: showsContext, highlight: highlight) }
            .binderRow(selected: navigator.sidePage == note.id)
            .noteActions(note, deleting: $deleting)
    }
}

extension View {
    func noteActions(_ note: StoredNote, deleting: Binding<UUID?>) -> some View {
        modifier(NoteActions(note: note, deleting: deleting))
    }
}

private struct NoteActions: ViewModifier {
    @Environment(NotesStore.self) private var notes
    let note: StoredNote
    @Binding var deleting: UUID?

    func body(content: Content) -> some View {
        content
            .swipeActions {
                // Not `.destructive`, which would slide the row away before the question is answered.
                Button("Delete", systemImage: "trash") { deleting = note.id }.tint(.red)
                Button(note.isPinned ? "Unpin" : "Pin", systemImage: note.isPinned ? "pin.slash" : "pin") {
                    notes.togglePinned(note.id)
                    Haptics.tap()
                }
                .tint(.orange)
            }
            .contextMenu { NoteActionButtons(note: note, deleting: $deleting) }
    }
}

/// The round New Note button, with a photo, checklist and file note over it.
struct NewNoteButtons: View {
    @Environment(NotesStore.self) private var notes
    @Environment(NotesNavigator.self) private var navigator
    let topicID: UUID?

    var body: some View {
        VStack(spacing: 12) {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Menu {
                    Button("Take Photo", systemImage: "camera") { create(picker: .camera) }
                    Button("Photo Library", systemImage: "photo.on.rectangle") { create(picker: .photos) }
                } label: { glyph("camera") }
                    .accessibilityLabel("New Photo Note")
            } else {
                button("camera", "New Photo Note") { create(picker: .photos) }
            }
            button("checkmark.square", "New Checklist") { create(text: "\n- [ ] ") }
            button("paperclip", "New File Note") { create(picker: .files) }
            Button { create() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(BinderPalette.fabFill, in: Circle())
                    .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Note")
        }
        .padding(.trailing, 18)
        .padding(.bottom, 14)
    }

    private func create(text: String = "", picker: AttachmentPicker? = nil) {
        let id = notes.createNote(inTopic: topicID, text: text)
        notes.pickerToShow = picker.map { (id, $0) }
        Haptics.tap()
        navigator.open(id)
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { glyph(symbol) }.buttonStyle(.plain).accessibilityLabel(label)
    }

    private func glyph(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 19))
            .foregroundStyle(.primary.opacity(0.9))
            .frame(width: 40, height: 40)
            .background(BinderPalette.listCanvas.opacity(0.82), in: Circle())
            .overlay(Circle().strokeBorder(BinderPalette.cardBorder, lineWidth: 0.5))
    }
}
#endif
