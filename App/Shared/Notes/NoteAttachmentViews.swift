#if os(iOS) || os(macOS)
import AVFoundation
import AfterwordCore
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

enum AttachmentFormat {
    static func type(_ attachment: NoteAttachment) -> UTType { UTType(attachment.contentType) ?? .data }
    static func isImage(_ attachment: NoteAttachment) -> Bool { type(attachment).conforms(to: .image) }
    static func isMovie(_ attachment: NoteAttachment) -> Bool { type(attachment).conforms(to: .audiovisualContent) }

    static func isAudio(_ attachment: NoteAttachment) -> Bool {
        type(attachment).conforms(to: .audio) || UTType(filenameExtension: attachment.fileExtension)?.conforms(to: .audio) == true
    }

    static func size(_ attachment: NoteAttachment) -> String { ByteCountFormatter.string(fromByteCount: attachment.byteCount, countStyle: .file) }

    static func icon(_ attachment: NoteAttachment) -> String {
        if isAudio(attachment) { return "waveform" }
        let icons: [(UTType, String)] = [
            (.image, "photo"), (.pdf, "doc.richtext"), (.movie, "film"), (.archive, "doc.zipper"), (.spreadsheet, "tablecells"),
            (.presentation, "rectangle.on.rectangle"), (.text, "doc.text"),
        ]
        let type = type(attachment)
        return icons.first { type.conforms(to: $0.0) }?.1 ?? "doc"
    }
}

/// What can be done with an attached file. The page it is on carries it out (`noteAttachments`).
enum AttachmentAction: Equatable {
    case open(NoteAttachment)
    case rename(NoteAttachment)
    case export(NoteAttachment)
    case remove(NoteAttachment)
}

/// A note's attachments, as a row of tiles under its text.
struct AttachmentStrip<Add: View>: View {
    @Environment(NotesStore.self) private var model
    let note: StoredNote
    let onAction: (AttachmentAction) -> Void
    /// What the Add menu offers.
    @ViewBuilder let add: Add

    var body: some View {
        let importing = model.importingAttachments[note.id] ?? 0
        if !note.attachments.isEmpty || importing > 0 {
            VStack(alignment: .leading, spacing: 6) {
                DenseSectionHeader(title: "Attachments", count: note.attachments.isEmpty ? nil : note.attachments.count) {
                    Menu { add } label: { Label("Add", systemImage: "plus") }
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Add Attachment")
                }
                .padding(.horizontal, 20)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(note.attachments) { attachment in
                            Button { onAction(.open(attachment)) } label: { AttachmentTile(note: note, attachment: attachment) }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Open", systemImage: "arrow.up.forward.square") { onAction(.open(attachment)) }
                                    Button("Rename…", systemImage: "pencil") { onAction(.rename(attachment)) }
                                    Button("Export…", systemImage: "square.and.arrow.up") { onAction(.export(attachment)) }
                                    Button("Remove…", systemImage: "trash", role: .destructive) { onAction(.remove(attachment)) }
                                }
                                .accessibilityIdentifier("attachment-\(attachment.filename)")
                        }
                        if importing > 0 {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(BinderPalette.fill)
                                .frame(width: AttachmentTile.side, height: AttachmentTile.side)
                                .overlay { ProgressView() }
                                .accessibilityLabel("Adding")
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 2)
                }
            }
            .padding(.top, 14)
        }
    }
}

private struct AttachmentTile: View {
    @Environment(NotesStore.self) private var model
    let note: StoredNote
    let attachment: NoteAttachment
    static let side: CGFloat = 84

    @State private var image: PlatformImage?

    var body: some View {
        let isHere = note.localAttachmentIDs.contains(attachment.id)
        let isDownloading = model.downloadingAttachments.contains(attachment.id)
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(BinderPalette.fill)
                if let image {
                    Image(platform: image).resizable().scaledToFill()
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: AttachmentFormat.icon(attachment)).font(.title2).foregroundStyle(.secondary)
                        Text(attachment.fileExtension.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                }
            }
            .frame(width: Self.side, height: Self.side)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .bottomTrailing) {
                if isDownloading {
                    ProgressView().controlSize(.small).padding(6)
                } else if !isHere {
                    Image(systemName: "icloud.and.arrow.down").font(.caption).foregroundStyle(.secondary).padding(6)
                }
            }
            Text(attachment.filename).font(.caption2).lineLimit(1).truncationMode(.middle)
            Text(AttachmentFormat.size(attachment)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .frame(width: Self.side)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(attachment.filename), \(AttachmentFormat.size(attachment))\(isHere ? "" : ", in iCloud")")
        .accessibilityAddTraits(.isButton)
        // Sound has no picture worth showing.
        .task(id: isHere) {
            if !AttachmentFormat.isAudio(attachment) { image = await model.thumbnail(for: attachment, of: note.id, points: Self.side) }
        }
    }
}

// MARK: - Opening, renaming, exporting and removing

extension View {
    /// Carries out what is chosen for a note's attachments.
    func noteAttachments(of noteID: UUID, action: Binding<AttachmentAction?>, store: AfterwordStore) -> some View {
        modifier(AttachmentActions(store: store, noteID: noteID, action: action))
    }
}

private struct AttachmentActions: ViewModifier {
    let store: AfterwordStore
    let noteID: UUID
    @Binding var action: AttachmentAction?

    @State private var renaming: NoteAttachment?
    @State private var newName = ""
    @State private var removing: NoteAttachment?
    @State private var playing: NoteAttachment?
    @State private var previewed: URL?
    @State private var exported: URL?

    private var model: NotesStore { store.notes }

    func body(content: Content) -> some View {
        content
            .onChange(of: action) { _, chosen in
                guard let chosen else { return }
                action = nil
                switch chosen {
                case .open(let attachment): Task { await open(attachment) }
                case .export(let attachment): Task { exported = await model.namedCopy(of: attachment, in: noteID) }
                case .rename(let attachment): (renaming, newName) = (attachment, attachment.filename)
                case .remove(let attachment): removing = attachment
                }
            }
            .quickLookPreview($previewed)
            .fileMover(isPresented: Binding(isPresent: $exported), file: exported) { result in
                if case .failure(let error) = result { model.alert = AlertMessage(title: "Couldn’t Export", message: error.localizedDescription) }
            }
            .sheet(item: $playing) { NoteAudioPlayer(store: store, noteID: noteID, attachment: $0) }
            .alert("Rename Attachment", isPresented: Binding(isPresent: $renaming), presenting: renaming) { attachment in
                TextField("Name", text: $newName)
                Button("Rename") { model.renameAttachment(attachment.id, in: noteID, to: newName) }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(
                "Remove “\(removing?.filename ?? "")”?", isPresented: Binding(isPresent: $removing), titleVisibility: .visible, presenting: removing
            ) { attachment in
                Button("Remove", role: .destructive) { model.removeAttachment(attachment.id, from: noteID) }
            } message: { _ in
                Text("The file will be deleted from this note on all your devices. This can’t be undone.")
            }
    }

    private func open(_ attachment: NoteAttachment) async {
        if AttachmentFormat.isAudio(attachment) {
            playing = attachment
            return
        }
        guard mayShow(attachment), let copy = await model.namedCopy(of: attachment, in: noteID) else { return }
        // A recording may have started while it downloaded.
        guard mayShow(attachment) else { return }
        if AttachmentFormat.isMovie(attachment) { store.playback.pause() }
        previewed = copy
    }

    private func mayShow(_ attachment: NoteAttachment) -> Bool {
        guard AttachmentFormat.isMovie(attachment), let refusal = store.noteAudioRefusal else { return true }
        model.alert = AlertMessage(title: "Can’t Play Now", message: refusal)
        return false
    }
}

/// Plays an attached sound with Afterword's one player, under the same rules as a recording: never over a recording or a
/// dictation.
private struct NoteAudioPlayer: View {
    @Environment(\.dismiss) private var dismiss
    let store: AfterwordStore
    let noteID: UUID
    let attachment: NoteAttachment

    /// The file, once it is on this device.
    @State private var file: URL?
    @State private var duration: TimeInterval = 0
    @State private var scrubbing: TimeInterval?
    /// Why it didn't play.
    @State private var refusal: String?
    @State private var isUnavailable = false

    private var playback: AudioPlaybackService { store.playback }
    private var isLoaded: Bool { playback.loadedRecordingID == attachment.id }
    private var isPlaying: Bool { isLoaded && playback.isPlaying }
    private var position: TimeInterval { scrubbing ?? (isLoaded ? playback.currentTimeSeconds : 0) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "waveform")
                    .font(.system(size: 40, weight: .medium))
                    .foregroundStyle(BinderPalette.tint)
                    .frame(width: 92, height: 92)
                    .background(BinderPalette.tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                VStack(spacing: 4) {
                    Text(attachment.filename).font(.headline).multilineTextAlignment(.center)
                    Text(AttachmentFormat.size(attachment)).font(.subheadline).foregroundStyle(.secondary)
                }
                if file == nil {
                    if isUnavailable { Text("This file isn’t on this device.").foregroundStyle(.secondary) } else { ProgressView("Downloading…") }
                } else {
                    controls
                }
                if let error = refusal {
                    Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }
            }
            .padding(24)
            .frame(maxWidth: 460, maxHeight: .infinity)
            .frame(maxWidth: .infinity)
            .navigationTitle("Audio")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .noteSheetSize(width: 420, height: 440)
        .presentationDetents([.medium, .large])
        .task {
            file = await store.notes.localFile(attachment, of: noteID)
            isUnavailable = file == nil
            guard let file else { return }
            duration = (try? await AVURLAsset(url: file).load(.duration).seconds) ?? 0
        }
        .onDisappear { playback.stopIfPlaying(recordingID: attachment.id) }
    }

    private var controls: some View {
        VStack(spacing: 14) {
            VStack(spacing: 4) {
                Slider(value: Binding(get: { position }, set: { scrubbing = $0 }), in: 0...max(duration, 0.01)) { isEditing in
                    guard !isEditing, let target = scrubbing else { return }
                    seek(to: target)
                    scrubbing = nil
                }
                .disabled(duration <= 0)
                .accessibilityLabel("Position")
                HStack {
                    Text(Self.clock(position))
                    Spacer()
                    Text("-" + Self.clock(max(0, duration - position)))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            HStack(spacing: 28) {
                Button("Back 15 Seconds", systemImage: "gobackward.15") { seek(to: position - 15) }.font(.title2)
                Button(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.circle.fill" : "play.circle.fill") {
                    refusal = file.flatMap { store.toggleNoteAudio(attachment.id, file: $0, duration: duration) }
                }
                .font(.system(size: 54))
                Button("Forward 15 Seconds", systemImage: "goforward.15") { seek(to: position + 15) }.font(.title2)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            Button("\(playback.playbackRate.formatted())×") {
                playback.setPlaybackRate(Self.rates.first { $0 > playback.playbackRate } ?? Self.rates[0])
            }
            .buttonStyle(.bordered)
            .monospacedDigit()
            .accessibilityLabel("Playback Speed \(playback.playbackRate.formatted())×")
        }
    }

    private static let rates: [Float] = [1, 1.25, 1.5, 2]

    private func seek(to seconds: TimeInterval) {
        guard let file else { return }
        refusal = store.seekNoteAudio(attachment.id, file: file, duration: duration, to: min(max(0, seconds), duration))
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        Duration.seconds(Int(seconds)).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}
#endif
