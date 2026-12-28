// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import VaultCore

/// Where a new attachment comes from.
enum AttachmentPicker: Identifiable {
    case photos
    case camera
    case files

    var id: Self { self }

    @MainActor static var cameraAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }
}

/// The three ways to add an attachment, as menu buttons.
struct AddAttachmentButtons: View {
    let onAdd: (AttachmentPicker) -> Void

    var body: some View {
        Button("Photo Library", systemImage: "photo.on.rectangle") { onAdd(.photos) }
        if AttachmentPicker.cameraAvailable {
            Button("Take Photo", systemImage: "camera") { onAdd(.camera) }
        }
        Button("Choose File", systemImage: "folder") { onAdd(.files) }
    }
}

enum AttachmentFormat {
    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func type(_ attachment: NoteAttachment) -> UTType? { UTType(attachment.type) }

    static func isImage(_ attachment: NoteAttachment) -> Bool { type(attachment)?.conforms(to: .image) == true }
    static func isPDF(_ attachment: NoteAttachment) -> Bool { type(attachment)?.conforms(to: .pdf) == true }

    private static let audioExtensions: Set<String> = ["aac", "m4a", "mp3", "wav", "caf", "aiff", "aif", "flac"]

    static func isAudio(_ attachment: NoteAttachment) -> Bool {
        if type(attachment)?.conforms(to: .audio) == true { return true }
        let ext = (attachment.name as NSString).pathExtension.lowercased()
        return audioExtensions.contains(ext)
    }

    static func audioFileTypeHint(_ attachment: NoteAttachment) -> String? {
        if let ut = type(attachment), ut.conforms(to: .audio) { return ut.identifier }
        let ext = (attachment.name as NSString).pathExtension
        guard !ext.isEmpty, let ut = UTType(filenameExtension: ext), ut.conforms(to: .audio) else { return nil }
        return ut.identifier
    }

    static func icon(_ attachment: NoteAttachment) -> String {
        guard let type = type(attachment) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .spreadsheet) { return "tablecells" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }
}

// MARK: - Strip

/// The note's attachments as a row of tiles under its text, above its sub-notes.
struct AttachmentStrip: View {
    @Environment(NotesStore.self) private var model
    let noteID: UUID
    let onAdd: (AttachmentPicker) -> Void
    let onOpen: (NoteAttachment) -> Void
    let onAction: (AttachmentAction) -> Void

    var body: some View {
        let attachments = model.items[noteID]?.note?.attachments ?? []
        let importing = model.importingAttachments[noteID] ?? 0
        if !attachments.isEmpty || importing > 0 {
            VStack(alignment: .leading, spacing: 6) {
                DenseSectionHeader(title: "Attachments", count: attachments.isEmpty ? nil : attachments.count) {
                    Menu {
                        AddAttachmentButtons(onAdd: onAdd)
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                    .accessibilityLabel("Add Attachment")
                }
                .padding(.horizontal, 20)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(attachments) { attachment in
                            Button { onOpen(attachment) } label: {
                                AttachmentTile(attachment: attachment)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                AttachmentActionButtons(attachment: attachment, onAction: onAction)
                            }
                            .accessibilityIdentifier("attachment-\(attachment.name)")
                        }
                        if importing > 0 {
                            VStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color(uiColor: .tertiarySystemFill))
                                    .frame(width: AttachmentTile.side, height: AttachmentTile.side)
                                    .overlay { ProgressView() }
                                Text("Encrypting…")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityIdentifier("attachment-importing")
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

enum AttachmentAction {
    case rename(NoteAttachment)
    case export(NoteAttachment)
    case remove(NoteAttachment)
}

struct AttachmentActionButtons: View {
    let attachment: NoteAttachment
    let onAction: (AttachmentAction) -> Void

    var body: some View {
        Button("Rename…", systemImage: "pencil") { onAction(.rename(attachment)) }
        Button("Export…", systemImage: "square.and.arrow.up") { onAction(.export(attachment)) }
        Button("Remove", systemImage: "trash", role: .destructive) { onAction(.remove(attachment)) }
    }
}

/// A thumbnail (decrypted on demand, kept in memory)
/// or a file icon, with the name and size underneath.
struct AttachmentTile: View {
    @Environment(NotesStore.self) private var model
    let attachment: NoteAttachment
    static let side: CGFloat = 84

    @State private var image: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(uiColor: .tertiarySystemFill))
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: Self.side, height: Self.side)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: AttachmentFormat.icon(attachment))
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text((attachment.name as NSString).pathExtension.uppercased())
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .frame(width: Self.side, height: Self.side)
            Text(attachment.name)
                .font(.caption2)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(AttachmentFormat.size(attachment.size))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .frame(width: Self.side)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(attachment.name), \(AttachmentFormat.size(attachment.size))")
        .task(id: attachment.thumbnail?.id) {
            image = await model.thumbnail(for: attachment)
        }
    }
}

// MARK: - Adding

/// The Photo Library, camera and Files pickers for one note, and what to do
/// with what they return. Applied once on the note screen.
struct AttachmentPickers: ViewModifier {
    @Environment(NotesStore.self) private var model
    let noteID: UUID
    @Binding var picker: AttachmentPicker?

    @State private var photoItems: [PhotosPickerItem] = []
    @State private var choosingFile = false

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: Binding(get: { picker == .photos }, set: { if !$0 { picker = nil } }),
                          selection: $photoItems, maxSelectionCount: 10, matching: .images, preferredItemEncoding: .current)
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                photoItems = []
                Task { await addPhotos(items) }
            }
            .fullScreenCover(isPresented: Binding(get: { picker == .camera }, set: { if !$0 { picker = nil } })) {
                CameraPicker { data in
                    picker = nil
                    if let data { Task { await model.addAttachments([.camera(data)], to: noteID) } }
                }
                .ignoresSafeArea()
            }
            // Files only: folders and packages (which are folders) can't be attached.
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    Task { await model.addAttachments(urls.map { .file($0) }, to: noteID) }
                case .failure(let error):
                    model.alert = AlertMessage(title: "Couldn't Add Attachment", message: model.message(for: error))
                }
            }
            .onChange(of: picker) { _, newValue in
                guard newValue == .files else { return }
                picker = nil
                choosingFile = true
            }
    }

    /// Loads each photo as stored in the library (with its metadata, which
    /// the model strips), in memory.
    private func addPhotos(_ items: [PhotosPickerItem]) async {
        var sources = [NotesStore.AttachmentSource]()
        for item in items {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                sources.append(.photo(data, type: item.supportedContentTypes.first))
            } catch {
                model.alert = AlertMessage(title: "Couldn't Add Photo", message: model.message(for: error))
            }
        }
        await model.addAttachments(sources, to: noteID)
    }
}

/// Takes one photo. The picture is encoded from its pixels, so it carries
/// no location or other camera metadata.
struct CameraPicker: UIViewControllerRepresentable {
    let onFinish: (Data?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let controller = UIImagePickerController()
        controller.sourceType = .camera
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onFinish: (Data?) -> Void
        init(onFinish: @escaping (Data?) -> Void) { self.onFinish = onFinish }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let image = info[.originalImage] as? UIImage
            onFinish(image.flatMap { Self.upright($0).jpegData(compressionQuality: 0.9) })
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { onFinish(nil) }

        /// Draws the picture upright, so the JPEG needs no orientation tag.
        static func upright(_ image: UIImage) -> UIImage {
            guard image.imageOrientation != .up else { return image }
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = image.scale
            return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }
        }
    }
}

// MARK: - Renaming, removing and exporting

/// Rename, Remove and Export… for attachments, wherever they're offered.
struct AttachmentActions: ViewModifier {
    @Environment(NotesStore.self) private var model
    let noteID: UUID
    @Binding var action: AttachmentAction?

    @State private var renaming: NoteAttachment?
    @State private var newName = ""
    @State private var removing: NoteAttachment?
    @State private var exporting: NoteAttachment?
    @State private var pickingFolder = false
    @State private var working = false
    /// Shown here, on whatever is in front (this may be inside a full-screen viewer).
    @State private var notice: AlertMessage?

    func body(content: Content) -> some View {
        content
            .onChange(of: actionID) {
                guard let action else { return }
                self.action = nil
                switch action {
                case .rename(let attachment):
                    newName = attachment.name
                    renaming = attachment
                case .remove(let attachment):
                    removing = attachment
                case .export(let attachment):
                    exporting = attachment
                    pickingFolder = true
                }
            }
            .alert("Rename Attachment", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Rename") {
                    if let renaming { model.renameAttachment(renaming.id, in: noteID, to: newName) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Remove this attachment?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    if let removing { model.removeAttachment(removing.id, from: noteID) }
                    Haptics.tap()
                }
            } message: {
                Text("It stays in this note's Version History until older versions are thinned out or the note is erased.")
            }
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                guard let attachment = exporting else { return }
                switch result {
                case .success(let folders):
                    if let folder = folders.first { export(attachment, to: folder) } else { exporting = nil }
                case .failure(let error):
                    exporting = nil
                    notice = AlertMessage(title: "Couldn't Export", message: model.message(for: error))
                }
            } onCancellation: {
                exporting = nil
            }
            .alert(notice?.title ?? "", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } }), presenting: notice) { _ in
                Button("OK", role: .cancel) {}
            } message: { notice in
                Text(notice.message)
            }
    }

    private var actionID: String? {
        switch action {
        case .rename(let attachment): "rename-\(attachment.id)"
        case .export(let attachment): "export-\(attachment.id)"
        case .remove(let attachment): "remove-\(attachment.id)"
        case nil: nil
        }
    }

    private func export(_ attachment: NoteAttachment, to folder: URL) {
        working = true
        Task {
            defer {
                working = false
                exporting = nil
            }
            do {
                let name = try await model.exportAttachment(attachment, to: folder)
                Haptics.success()
                notice = AlertMessage(title: "Exported", message: "Saved \u{201C}\(name)\u{201D} in \(folder.lastPathComponent).")
            } catch {
                notice = AlertMessage(title: "Couldn't Export", message: model.message(for: error))
            }
        }
    }
}

// MARK: - Viewing

/// One attachment, full screen: a photo (zoomable), a PDF (pages rendered
/// to images), audio, or a card for other kinds of file. Everything is
/// decrypted in memory and dropped when the viewer closes.
struct AttachmentViewer: View {
    @Environment(NotesStore.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(AfterwordStore.self) private var store
    let noteID: UUID
    let attachment: NoteAttachment

    @State private var image: UIImage?
    @State private var pdf: CGPDFDocument?
    @State private var audio: NoteAudio?
    @State private var fallbackToFileCard = false
    @State private var failure: String?
    @State private var action: AttachmentAction?

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(current.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            AttachmentActionButtons(attachment: current) { chosen in
                                action = chosen
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("Attachment Options")
                    }
                }
        }
        .modifier(AttachmentActions(noteID: noteID, action: $action))
        .task { await load() }
        .onChange(of: stillAttached) { _, attached in
            if !attached { dismiss() }
        }
        .onDisappear { clear() }
    }

    /// The attachment as it is now (it may have been renamed).
    private var current: NoteAttachment {
        model.items[noteID]?.note?.attachments.first { $0.id == attachment.id } ?? attachment
    }

    private var stillAttached: Bool {
        model.items[noteID]?.note?.attachments.contains { $0.id == attachment.id } ?? false
    }

    @ViewBuilder
    private var content: some View {
        if let image {
            ZoomableImage(image: image)
                .ignoresSafeArea(edges: .bottom)
                .accessibilityIdentifier("attachment-image")
        } else if let pdf {
            PDFPages(document: pdf)
                .accessibilityIdentifier("attachment-pdf")
        } else if let audio {
            AudioAttachmentView(attachment: current, audio: audio)
                .accessibilityIdentifier("attachment-audio-player")
        } else if let failure {
            ContentUnavailableView("Can't Open", systemImage: "exclamationmark.triangle", description: Text(failure))
        } else if !fallbackToFileCard && (AttachmentFormat.isImage(attachment) || AttachmentFormat.isPDF(attachment) || AttachmentFormat.isAudio(attachment)) {
            ProgressView()
        } else {
            FileCard(attachment: current) { action = .export(current) }
        }
    }

    private func load() async {
        let isImg = AttachmentFormat.isImage(attachment)
        let isPDF = AttachmentFormat.isPDF(attachment)
        let isAudio = AttachmentFormat.isAudio(attachment)
        guard isImg || isPDF || isAudio else { return }
        do {
            let data = try await model.attachmentData(attachment)
            if isPDF {
                guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider) else {
                    failure = "This PDF can't be read."
                    return
                }
                pdf = document
            } else if isAudio {
                audio = NoteAudio(id: attachment.id, data: data, typeHint: AttachmentFormat.audioFileTypeHint(attachment))
                // A format the iPhone can't play: offer Export.
                if audio == nil { fallbackToFileCard = true }
            } else {
                guard let decoded = UIImage(data: data) else {
                    failure = "This picture can't be shown."
                    return
                }
                image = decoded
            }
        } catch {
            failure = model.message(for: error)
        }
    }

    private func clear() {
        if let audio { store.playback.stopIfPlaying(recordingID: audio.id) }
        audio = nil
        image = nil
        pdf = nil
    }
}

/// The player for an audio attachment. It plays through Afterword's one playback service, under the same rules as a
/// recording (`AfterwordStore.toggleNoteAudio`): opening it touches nothing, and it never takes the audio session
/// from a recording or a dictation.
struct AudioAttachmentView: View {
    @Environment(AfterwordStore.self) private var store
    let attachment: NoteAttachment
    let audio: NoteAudio

    @State private var scrubbing: TimeInterval?
    /// Why Play didn't start.
    @State private var refusal: String?

    private var playback: AudioPlaybackService { store.playback }
    private var isLoaded: Bool { playback.loadedRecordingID == audio.id }
    private var isPlaying: Bool { isLoaded && playback.isPlaying }

    private var displayedTime: TimeInterval {
        scrubbing ?? (isLoaded ? playback.currentTimeSeconds : 0)
    }

    private func seek(to seconds: TimeInterval) {
        refusal = store.seekNoteAudio(audio, toSeconds: seconds)
    }

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(libraryTint.opacity(0.14))
                    .frame(width: 104, height: 104)
                Image(systemName: "waveform")
                    .font(.system(size: 44, weight: .medium))
                    .foregroundStyle(libraryTint)
            }

            VStack(spacing: 6) {
                Text(attachment.name)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text([AttachmentFormat.type(attachment)?.localizedDescription, AttachmentFormat.size(attachment.size)]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 6) {
                Slider(
                    value: Binding(
                        get: { displayedTime },
                        set: { scrubbing = $0 }
                    ),
                    in: 0 ... max(audio.duration, 0.01),
                    onEditingChanged: { editing in
                        if !editing, let target = scrubbing {
                            seek(to: target)
                            scrubbing = nil
                        }
                    }
                )
                .disabled(audio.duration <= 0)

                HStack {
                    Text(Self.formatTime(displayedTime))
                    Spacer()
                    Text("-" + Self.formatTime(max(0, audio.duration - displayedTime)))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 28) {
                Button { seek(to: displayedTime - 15) } label: {
                    Image(systemName: "gobackward.15")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Back 15 Seconds")

                Button { refusal = store.toggleNoteAudio(audio) } label: {
                    Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 62))
                }
                .accessibilityLabel(isPlaying ? "Pause" : "Play")

                Button { seek(to: displayedTime + 15) } label: {
                    Image(systemName: "goforward.15")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("Forward 15 Seconds")
            }

            Button { playback.setPlaybackRate(Self.rates.first { $0 > playback.playbackRate } ?? Self.rates[0]) } label: {
                Text(Self.formatRate(playback.playbackRate))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color(uiColor: .secondarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playback Speed \(Self.formatRate(playback.playbackRate))")

            if let error = refusal ?? (isLoaded ? playback.lastError : nil) {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }

            Spacer()
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 20)
        .frame(maxWidth: 460)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static let rates: [Float] = [1, 1.25, 1.5, 2]

    private static func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    private static func formatRate(_ rate: Float) -> String {
        if rate == Float(Int(rate)) { return "\(Int(rate))×" }
        return "\(String(format: "%g", rate))×"
    }
}

/// Name, kind and size, with Export…, for files the app doesn't show itself.
struct FileCard: View {
    let attachment: NoteAttachment
    let onExport: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: AttachmentFormat.icon(attachment))
                .font(.system(size: 54))
                .foregroundStyle(.secondary)
            Text(attachment.name)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text([AttachmentFormat.type(attachment)?.localizedDescription, AttachmentFormat.size(attachment.size)]
                    .compactMap { $0 }.joined(separator: " · "))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button("Export…", systemImage: "square.and.arrow.up", action: onExport)
                .buttonStyle(.borderedProminent)
            Text("Afterword doesn’t open this kind of file itself. Export it to open it elsewhere.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("attachment-file-card")
    }
}

/// A picture in a scroll view that zooms with a pinch or a double tap.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 5
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.backgroundColor = .systemBackground
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit
        view.isUserInteractionEnabled = true
        view.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(view)
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            view.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            view.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            view.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            view.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
        ])
        context.coordinator.imageView = view
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.imageView?.image = image
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func doubleTapped(_ recognizer: UITapGestureRecognizer) {
            guard let scroll = recognizer.view as? UIScrollView else { return }
            if scroll.zoomScale > 1 {
                scroll.setZoomScale(1, animated: true)
            } else {
                let point = recognizer.location(in: imageView)
                let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
                scroll.zoom(to: CGRect(origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2), size: size), animated: true)
            }
        }
    }
}

/// A PDF's pages as images, rendered as they scroll into view. Tapping a
/// page opens it larger, zoomable.
struct PDFPages: View {
    let document: CGPDFDocument
    @State private var zoomed: Int?
    @State private var viewWidth: CGFloat = 390

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(1 ... max(1, document.numberOfPages), id: \.self) { number in
                        PDFPageImage(document: document, number: number, width: geometry.size.width - 24)
                            .onTapGesture { zoomed = number }
                    }
                }
                .padding(12)
            }
            .background(Color(uiColor: .secondarySystemBackground))
            .onAppear { viewWidth = geometry.size.width }
            .onChange(of: geometry.size.width) { _, width in viewWidth = width }
        }
        .fullScreenCover(item: Binding(get: { zoomed.map(ZoomedPage.init) }, set: { zoomed = $0?.number })) { page in
            ZoomedPDFPage(document: document, number: page.number, width: viewWidth) { zoomed = nil }
        }
    }

    struct ZoomedPage: Identifiable {
        let number: Int
        var id: Int { number }
    }
}

/// One PDF page, large and zoomable, rendered once when it opens.
struct ZoomedPDFPage: View {
    let document: CGPDFDocument
    let number: Int
    let width: CGFloat
    let onDone: () -> Void
    @State private var image: UIImage?

    var body: some View {
        NavigationStack {
            Group {
                if let image {
                    ZoomableImage(image: image)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Page \(number)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onDone)
                }
            }
        }
        // Sharp enough to zoom in: about three times the screen's width in pixels.
        .task { image = PDFPageImage.render(document, number, width: width * 3) }
        .onDisappear { image = nil }
    }
}

struct PDFPageImage: View {
    let document: CGPDFDocument
    let number: Int
    let width: CGFloat
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Rectangle()
                    .fill(Color.white)
                    .aspectRatio(Self.aspectRatio(document, number), contentMode: .fit)
            }
        }
        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
        .task(id: width) { image = Self.render(document, number, width: width * 2) }
        .onDisappear { image = nil }
        .accessibilityLabel("Page \(number)")
    }

    /// The page's size as shown, after its own rotation (a scanned page is
    /// often stored sideways with /Rotate 90).
    static func displaySize(_ page: CGPDFPage) -> CGSize {
        let box = page.getBoxRect(.cropBox)
        return page.rotationAngle % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
    }

    static func aspectRatio(_ document: CGPDFDocument, _ number: Int) -> CGFloat {
        guard let size = document.page(at: number).map(displaySize), size.height > 0 else { return 0.77 }
        return size.width / size.height
    }

    /// Draws one page, upright, on white at `width` pixels.
    static func render(_ document: CGPDFDocument, _ number: Int, width: CGFloat) -> UIImage? {
        guard let page = document.page(at: number) else { return nil }
        let shown = displaySize(page)
        guard shown.width > 0, shown.height > 0, width > 0 else { return nil }
        let size = CGSize(width: width, height: (width * shown.height / shown.width).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let cg = context.cgContext
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: 1, y: -1)
            // Scales the page to fit and applies its /Rotate. (It only scales
            // down, so scale up first for pages smaller than the image.)
            let scale = max(1, max(size.width / shown.width, size.height / shown.height))
            cg.scaleBy(x: scale, y: scale)
            let target = CGRect(origin: .zero, size: CGSize(width: size.width / scale, height: size.height / scale))
            cg.concatenate(page.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
            cg.drawPDFPage(page)
        }
    }
}
