// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import SwiftUI

/// How Notes shows its pages.
enum PageLayout {
    /// One stack: lists, then the open page pushed on top (iPhone, iPhone Duo closed).
    case stacked
    /// Two columns: lists on the left, the open page on the right (iPhone Duo held open sideways).
    case split
}

/// Opens a page from a list: pushed on top in `.stacked`, shown in the right
/// column (replacing whatever page was there) in `.split`.
struct OpenPageAction {
    let open: @MainActor (UUID) -> Void

    @MainActor func callAsFunction(_ id: UUID) { open(id) }
}

extension EnvironmentValues {
    @Entry var pageLayout: PageLayout = .stacked
    @Entry var openPage = OpenPageAction { _ in }
    /// The page shown in the right column, for highlighting its row (`.split` only).
    @Entry var openPageID: UUID? = nil
    /// Shows the list column if the sidebar was hidden (`.split` only).
    @Entry var revealList = RevealListAction { }
}

/// Brings back a hidden list column, e.g. after tapping a section chip on a page.
struct RevealListAction {
    let reveal: @MainActor () -> Void

    @MainActor func callAsFunction() { reveal() }
}

extension Route {
    var isPage: Bool {
        if case .note = self { return true }
        return false
    }

    var pageID: UUID? {
        if case .note(let id) = self { return id }
        return nil
    }
}

extension Array where Element == Route {
    /// Sections, lists and Recently Deleted, in order.
    var listRoutes: [Route] { filter { !$0.isPage } }
    /// The open page, then pages pushed on top of it (sub-pages, links), in order.
    var pageRoutes: [Route] { filter(\.isPage) }
}

/// The navigation of Notes. Narrow windows get a single stack. Wide, tall
/// windows (iPhone Duo held open sideways) get two columns: the lists on
/// the left, the open page on the right. Both columns read and write the same
/// `path`, which is kept as list routes followed by page routes, so folding or
/// unfolding keeps what's open.
struct NotesColumns<Root: View>: View {
    @Environment(NotesStore.self) private var model
    @Binding var path: [Route]
    let layout: PageLayout
    @ViewBuilder let root: () -> Root

    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        switch layout {
        case .stacked:
            NavigationStack(path: $path) {
                root()
                    .navigationDestination(for: Route.self) { destination(for: $0) }
            }
            .environment(\.openPage, OpenPageAction { [path = $path] id in
                path.wrappedValue.append(.note(id))
            })
        case .split:
            NavigationSplitView(columnVisibility: $columnVisibility) {
                NavigationStack(path: listPath) {
                    root()
                        .navigationDestination(for: Route.self) { destination(for: $0) }
                }
                .environment(\.openPageID, path.pageRoutes.first?.pageID)
                .navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 420)
            } detail: {
                NavigationStack(path: pushedPages) {
                    Group {
                        if let rootID = path.pageRoutes.first?.pageID {
                            // A new identity per page, so the old page's
                            // onDisappear runs (and sees it's no longer in the path).
                            NoteDetailView(id: rootID, path: $path)
                                .id(rootID)
                        } else {
                            NoPageOpenView(onNewPage: newPage)
                        }
                    }
                    .navigationDestination(for: Route.self) { destination(for: $0) }
                }
            }
            .navigationSplitViewStyle(.balanced)
            .environment(\.pageLayout, .split)
            .environment(\.openPage, OpenPageAction { [path = $path] id in
                path.wrappedValue = path.wrappedValue.listRoutes + [.note(id)]
            })
            .environment(\.revealList, RevealListAction { [visibility = $columnVisibility] in
                if visibility.wrappedValue == .detailOnly { visibility.wrappedValue = .all }
            })
            .onChange(of: path, initial: true) {
                let normalized = path.listRoutes + path.pageRoutes
                if normalized != path { path = normalized }
            }
            .onChange(of: path.listRoutes) {
                // Opening a section from a page shows the list column again.
                if columnVisibility == .detailOnly { columnVisibility = .all }
            }
        }
    }

    /// The left column's stack: list routes only. A page that arrives here
    /// opens in the right column instead.
    private var listPath: Binding<[Route]> {
        Binding(
            get: { path.listRoutes },
            set: { newValue in
                let pages = newValue.pageRoutes
                path = newValue.listRoutes + (pages.last.map { [$0] } ?? path.pageRoutes)
            }
        )
    }

    /// The right column's stack: pages pushed on top of the open page.
    private var pushedPages: Binding<[Route]> {
        Binding(
            get: { Array(path.pageRoutes.dropFirst()) },
            set: { newValue in
                guard let rootPage = path.pageRoutes.first else {
                    path = path.listRoutes + newValue
                    return
                }
                path = path.listRoutes + newValue.listRoutes + [rootPage] + newValue.pageRoutes
            }
        )
    }

    @ViewBuilder
    private func destination(for route: Route) -> some View {
        switch route {
        case .notes(.topic(let id)):
            TopicView(topicID: id, path: $path)
        case .notes(let filter):
            NoteListView(filter: filter, path: $path)
        case .note(let id):
            NoteDetailView(id: id, path: $path)
        case .recentlyDeleted:
            RecentlyDeletedView()
        }
    }

    /// New page from the empty right column, filed in the section shown on the left.
    private func newPage() {
        var topicID: UUID?
        if case .notes(.topic(let id))? = path.listRoutes.last { topicID = id }
        guard let id = model.createNote(inTopic: topicID) else { return }
        Haptics.tap()
        path = path.listRoutes + [.note(id)]
    }
}

/// The right column before any page is open.
struct NoPageOpenView: View {
    let onNewPage: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("No Page Open", systemImage: "doc.text")
        } description: {
            Text("Choose a page on the left, or start a new one.")
        } actions: {
            Button("New Page", systemImage: "square.and.pencil", action: onNewPage)
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BinderPalette.pageCanvas.ignoresSafeArea())
    }
}

/// A list row that opens a page: a navigation link on one stack, a button
/// that fills the right column when there are two.
struct PageLink<Label: View>: View {
    @Environment(\.pageLayout) private var layout
    @Environment(\.openPage) private var openPage
    let id: UUID
    @ViewBuilder let label: () -> Label

    var body: some View {
        switch layout {
        case .stacked:
            NavigationLink(value: Route.note(id)) { label() }
                .navigationLinkIndicatorVisibility(.hidden)
        case .split:
            Button { openPage(id) } label: {
                label()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}
