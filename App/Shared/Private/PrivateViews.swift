#if os(iOS) || os(macOS)
import AfterwordCore
import SwiftUI

/// In place of the section while it is locked.
struct PrivateLockedView: View {
    let section: PrivateSection

    var body: some View {
        ContentUnavailableView {
            Label("Private Is Locked", systemImage: "lock")
        } actions: {
            Button("Unlock") { Task { await section.unlock() } }
                .buttonStyle(.borderedProminent)
                .disabled(section.isUnlocking)
        }
    }
}

/// What the app switcher shows of the section.
struct PrivateCover: View {
    var body: some View {
        Image(systemName: "lock.fill")
            .font(.system(size: 44))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
            .ignoresSafeArea()
    }
}

extension PrivateSection {
    /// What its lists have to say above their rows.
    var notices: [AppNotice] {
        var notices: [AppNotice] = []
        if let store, let message = store.bannerMessage {
            notices.append(AppNotice(id: "banner", symbol: "info.circle", tint: .accentColor, message: message, dismiss: { store.dismissBanner() }))
        }
        if isSyncPaused {
            notices.append(AppNotice(
                id: "paused", symbol: "icloud.slash", tint: .orange,
                message: "Private isn’t syncing: its iCloud data was deleted. What is on this device is still here.",
                action: ("Upload It Again", { [weak self] in Task { await self?.resumeSync() } })
            ))
        }
        if unreadableCount > 0 {
            let items = unreadableCount == 1 ? "1 item" : "\(unreadableCount) items"
            notices.append(AppNotice(
                id: "unreadable", symbol: "key", tint: .orange,
                message: "\(items) can’t be opened here yet. The key comes with iCloud Keychain and may still be on its way."
            ))
        }
        return notices
    }
}

extension View {
    /// Asks before something moves into the Private section or out of it, says what went wrong, and holds everything
    /// still during a move. `isInside` is true on the section's own screens, which can lie over the library's.
    func privateSection(_ section: PrivateSection, isInside: Bool) -> some View {
        modifier(PrivateSectionDialogs(section: section, isInside: isInside))
    }
}

private struct PrivateSectionDialogs: ViewModifier {
    let section: PrivateSection
    let isInside: Bool

    private var isOnTop: Bool { section.isShowing == isInside }

    func body(content: Content) -> some View {
        @Bindable var section = section
        content
            .overlay {
                if section.isMoving, isOnTop {
                    ProgressView("Moving…")
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // Nothing may be edited that is being copied.
                        .background(.black.opacity(0.15))
                        .ignoresSafeArea()
                        .accessibilityAddTraits(.isModal)
                }
            }
            .confirmationDialog(
                section.request?.title ?? "",
                isPresented: Binding(get: { section.request != nil && isOnTop }, set: { if !$0, isOnTop { section.request = nil } }),
                titleVisibility: .visible, presenting: section.request
            ) { request in
                if !request.notesOfRecordings.isEmpty {
                    Button(request.notesOfRecordings.count == 1 ? "Move with Its Note" : "Move with Its \(request.notesOfRecordings.count) Notes") {
                        carryOut(request, notes: request.notesOfRecordings)
                    }
                    Button("Move Without") { carryOut(request, notes: []) }
                } else {
                    Button("Move") { carryOut(request, notes: request.notes) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.message) }
            .alert(
                section.alert?.title ?? "",
                isPresented: Binding(get: { section.alert != nil && isOnTop }, set: { if !$0, isOnTop { section.alert = nil } }),
                presenting: section.alert
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text($0.message) }
    }

    private func carryOut(_ request: PrivateSection.MoveRequest, notes: Set<UUID>) {
        Task { await section.move(request.direction, recordings: request.recordings, notes: notes) }
    }
}

private extension PrivateSection.MoveRequest {
    private var what: String {
        if recordings.isEmpty { return notes.count == 1 ? "Note" : "\(notes.count) Notes" }
        return recordings.count == 1 ? "Recording" : "\(recordings.count) Recordings"
    }

    var title: String { direction == .intoPrivate ? "Move \(what) to Private?" : "Move \(what) Out of Private?" }

    var message: String {
        var parts = [
            direction == .intoPrivate
                ? "It leaves your library on all your devices, and opens only in Private."
                : "It shows in your library on all your devices again."
        ]
        if otherCaptures > 0 {
            parts.append(otherCaptures == 1 ? "The other capture of the same event goes along." : "\(otherCaptures) other captures of the same event go along.")
        }
        if hasSubNotes { parts.append("Sub-notes go along.") }
        return parts.joined(separator: " ")
    }
}

/// Moves recordings into the Private section, or out of it when they are in it.
struct MoveAcrossButton: View {
    let store: AfterwordStore
    let recordings: Set<UUID>

    var body: some View {
        Button(store.isPrivate ? "Move Out of Private…" : "Move to Private…", systemImage: store.isPrivate ? "lock.open" : "lock") {
            store.privateSection.ask(store.isPrivate ? .outOfPrivate : .intoPrivate, recordings: recordings)
        }
    }
}
#endif
