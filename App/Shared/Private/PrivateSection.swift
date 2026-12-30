#if os(iOS) || os(macOS)
import AfterwordCore
import LocalAuthentication
import Observation
#if os(macOS)
import QuickLookUI
#endif
import SwiftUI

/// The library's Private section: recordings and notes that show only after Face ID, Touch ID or the passcode, and one
/// state for both. Unlocked, it has a store like the library's own; locking lets go of that store, and with it of the key
/// and of everything read with it. It locks by itself (`PrivateLockTimer`) and when a Mac's screen locks.
@MainActor @Observable
final class PrivateSection {
    /// What is in it. Nil while it is locked.
    private(set) var store: AfterwordStore?
    private(set) var isUnlocking = false
    /// Recordings or notes are on their way in or out.
    private(set) var isMoving = false
    /// The user deleted the section's iCloud data: nothing is sent until they say so.
    private(set) var isSyncPaused = false
    /// How many recordings and notes here couldn't be read, most likely for want of their key.
    private(set) var unreadableCount = 0
    var alert: AlertMessage?
    /// One of its screens is showing. Only what is done there keeps it unlocked.
    #if os(iOS)
    var isShowing: Bool { openPage != nil }
    /// What its screens, which lie over the library's, opened with. Nil closes them.
    var openPage: Page? { didSet { tellKeyboard() } }

    enum Page { case recordings, notes }
    #else
    var isShowing = false { didSet { if isShowing { library.dictation?.privateSectionAppeared() } } }
    #endif
    /// A move that waits for a yes.
    var request: MoveRequest?

    struct MoveRequest: Equatable {
        var direction: PrivateMove.Direction
        var recordings: Set<UUID> = []
        var notes: Set<UUID> = []
        /// How many other captures of the same events go along.
        var otherCaptures = 0
        var hasSubNotes = false
        /// Notes made from those recordings, which can come along.
        var notesOfRecordings: Set<UUID> = []
    }

    @ObservationIgnored private unowned let library: AfterwordStore
    @ObservationIgnored private var session: (stores: PrivateStores, openedFiles: URL)?
    @ObservationIgnored private var timer: PrivateLockTimer?
    @ObservationIgnored private var lockTask: Task<Void, Never>?
    /// The last lock, until everything of it has stopped.
    @ObservationIgnored private var locking: Task<Void, Never>?
    /// Typing that couldn't be saved before it locked: shown again, and saved, when it is unlocked.
    @ObservationIgnored private var unsaved: NotesStore.Unsaved?
    /// The last look for new recordings and shared things, until it is over (`takeIn`).
    @ObservationIgnored private var takingIn: Task<Void, Never>?
    /// Opened files from before it locked, which a move that is still under way reads.
    @ObservationIgnored private var filesOfMove: [URL] = []
    #if os(iOS)
    @ObservationIgnored private var cover: UIWindow?
    @ObservationIgnored private var tellingKeyboard: Task<Void, Never>?
    @ObservationIgnored private var isInFront = true
    #else
    @ObservationIgnored private var inputMonitor: Any?
    #endif

    private enum Problem: LocalizedError {
        case noPasscode, keyIsElsewhere

        var errorDescription: String? {
            switch self {
            case .noPasscode:
                #if os(iOS)
                "Set a passcode for this iPhone in Settings to use Private."
                #else
                "Set a password for your account on this Mac to use Private."
                #endif
            case .keyIsElsewhere:
                "Private was set up on another device, and its key hasn’t arrived here yet. It comes with iCloud Keychain: turn on Passwords in iCloud settings on both devices, then try again."
            }
        }
    }

    init(library: AfterwordStore) {
        self.library = library
        observeDevice()
    }

    private var replica: PrivateReplica { PrivateReplica(libraryRoot: library.rootURL) }
    private var journal: PrivateMoveJournal { PrivateMoveJournal(libraryRoot: library.rootURL) }

    /// Where the files are that had to be opened, a folder for each time it was unlocked.
    private static func openedFilesFolder(libraryRoot: URL) -> URL {
        PrivateReplica(libraryRoot: libraryRoot).rootURL.appendingPathComponent("Open", isDirectory: true)
    }

    /// Deletes what a crash or a kill left open. Only the copy of Afterword that owns the library may call this.
    static func removeOpenedFiles(libraryRoot: URL) {
        try? FileManager.default.removeItem(at: openedFilesFolder(libraryRoot: libraryRoot))
    }

    // MARK: - Unlocking

    /// Asks who it is, and opens the section for them. False when it stays locked.
    @discardableResult
    func unlock() async -> Bool {
        if store != nil { return true }
        guard !isUnlocking, library.requireLibrary() else { return false }
        isUnlocking = true
        defer { isUnlocking = false }
        await locking?.value
        do {
            guard try await authenticate() else { return false }
            try await open(with: keys())
            return true
        } catch {
            library.log.error("Private: couldn't be unlocked: \(error)")
            alert = AlertMessage(title: "Couldn’t Open Private", message: error.localizedDescription)
            return false
        }
    }

    private func authenticate() async throws -> Bool {
        if AfterwordStore.isDemoMode { return true }
        #if os(iOS)
        let reason = "Open your private recordings and notes."
        #else
        let reason = "open your private recordings and notes"
        #endif
        do {
            return try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel: return false
            case .passcodeNotSet: throw Problem.noPasscode
            default: throw error
            }
        }
    }

    private func keys() async throws -> PrivateKeyRing {
        if AfterwordStore.isDemoMode, let key = PrivateKey(keychainData: Data(count: 40)), let ring = PrivateKeyRing([key]) { return ring }
        let keychain = PrivateKeychain()
        // Not the iCloud Keychain of someone else, who signed in here since.
        func mayUseICloud() async -> Bool { await library.cloudSync?.isAccountConfirmed() ?? false }
        if let ring = PrivateKeyRing(try keychain.keys(mayUseICloud: await mayUseICloud())) { return ring }
        // No key yet. Before one is made, find out whether another device has a section already.
        _ = await library.cloudSync?.syncNow()
        if let ring = PrivateKeyRing(try keychain.keys(mayUseICloud: await mayUseICloud())) { return ring }
        let replica = replica
        let isSetUp = await Task.detached { replica.items().contains { !replica.isDeleted($0) } }.value
        guard !isSetUp else { throw Problem.keyIsElsewhere }
        let key = PrivateKey()
        try keychain.add(key, mayUseICloud: await mayUseICloud())
        library.log.info("Private: made its key")
        guard let ring = PrivateKeyRing([key]) else { throw Problem.keyIsElsewhere }
        return ring
    }

    private func open(with keys: PrivateKeyRing) async throws {
        let openedFiles = Self.openedFilesFolder(libraryRoot: library.rootURL).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try openedFiles.createBackupExcludedDirectory()
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #if os(iOS)
        // What is written in it can't be read while the iPhone is locked.
        attributes[.protectionKey] = FileProtectionType.complete
        #endif
        try FileManager.default.setAttributes(attributes, ofItemAtPath: openedFiles.path)

        let stores = PrivateStores(libraryRoot: library.rootURL, keys: keys)
        let store = AfterwordStore(privateStores: stores, openedFiles: openedFiles, beside: library, section: self)
        await store.notes.reload()
        await store.refreshLibrary()
        isSyncPaused = await library.cloudSync?.isPrivateSyncPaused() ?? false
        session = (stores, openedFiles)
        self.store = store
        if let unsaved { store.notes.takeOver(unsaved) }
        unsaved = nil
        library.log.info("Private: unlocked")
        timer = PrivateLockTimer(unlockedAt: .now)
        #if os(macOS)
        inputMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .scrollWheel, .mouseMoved]
        ) { [weak self] event in
            self?.used()
            return event
        }
        if !NSApplication.shared.isActive { timer?.leave(at: .now) }
        #else
        TouchObserver.watch { [weak self] in self?.used() }
        isInFront = true
        tellKeyboard()
        #endif
        scheduleLock()

        Task {
            await library.cloudSync?.setPrivateStores(stores)
            #if os(iOS)
            do { try inbox?.publish(keys.sealing.inboxKey) } catch { library.log.error("Private: the share sheet didn't get its key: \(error)") }
            #endif
            await takeIn()
            await countUnreadable()
            await finishMoves()
            await store.transcription?.startup()
            // Only what is still in Recently Deleted once this device knows what was restored elsewhere.
            if let cloud = library.cloudSync, await cloud.syncNow() { await cloud.expirePrivateItems() }
        }
    }

    /// Shows what sync or a move changed.
    func refresh() async {
        isSyncPaused = await library.cloudSync?.isPrivateSyncPaused() ?? false
        guard let store else { return }
        await store.notes.reload()
        let live = Set(store.liveRecordings.map(\.id))
        await store.refreshLibrary()
        let gone = live.subtracting(store.liveRecordings.map(\.id))
        if !gone.isEmpty { await store.stopUsing(gone) }
        store.stopPlayingDeleted()
        store.transcription?.scheduleDrain()
        await countUnreadable()
    }

    private func countUnreadable() async {
        guard let session else { return }
        let replica = replica
        unreadableCount = await Task.detached {
            var there = 0
            for item in replica.items() where !replica.isDeleted(item) {
                switch item {
                case .recording, .note: there += 1
                default: break
                }
            }
            let recordings = (try? await session.stores.recordings.listRecordings(includeTrashed: true, includeTombstones: false).count) ?? 0
            let notes = (try? session.stores.notes.listNotes(includeTrashed: true).count) ?? 0
            return max(0, there - recordings - notes)
        }.value
        #if os(iOS)
        // What couldn't be taken in for want of its key.
        if let inbox { unreadableCount += inbox.pendingPrivate().count { (try? inbox.privateItem($0, with: session.stores.keys)) == nil } }
        #endif
    }

    /// Sends the section to iCloud again after its data there was deleted.
    func resumeSync() async {
        await library.cloudSync?.resumePrivateAfterUserPurge()
        await refresh()
    }

    // MARK: - Locking

    /// Locks it. What the task does goes on after nothing is shown anymore: stopping work, and deleting opened files. A move
    /// that is under way goes on too, with the key it has.
    @discardableResult
    func lock() -> Task<Void, Never>? {
        guard let store, let session else { return locking }
        store.closePrivate()
        unsaved = store.notes.unsaved
        self.store = nil
        self.session = nil
        timer = nil
        unreadableCount = 0
        lockTask?.cancel()
        #if os(macOS)
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        library.dictation?.forgetPrivateDictation()
        // The panel is the whole app's: it would go on showing a file from the section.
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
           panel.currentPreviewItem?.previewItemURL?.path.hasPrefix(session.openedFiles.path + "/") == true { panel.close() }
        #else
        TouchObserver.stopWatching()
        cover = nil
        tellKeyboard()
        library.dictationSession?.forgetPrivateDictation()
        #endif
        library.log.info("Private: locked")
        let isMoving = isMoving
        if isMoving { filesOfMove.append(session.openedFiles) }
        let task = Task { [library] in
            await library.cloudSync?.setPrivateStores(nil)
            await store.transcription?.prepareForGracefulTermination()
            if !isMoving { try? FileManager.default.removeItem(at: session.openedFiles) }
        }
        // What was being taken in may have opened one more file since.
        if !isMoving, let takingIn {
            Task {
                await takingIn.value
                try? FileManager.default.removeItem(at: session.openedFiles)
            }
        }
        locking = task
        return task
    }

    private func used() {
        if isShowing { timer?.use(at: .now) }
    }

    /// It is played or worked on without a hand being laid on it. That keeps it unlocked while Afterword is in front.
    private var isBusy: Bool {
        guard let store else { return false }
        #if os(macOS)
        if library.dictation?.hasPrivateDictation == true { return true }
        #endif
        return library.capture.privateRecordingID != nil || store.isPlayingPrivate || store.transcription?.hasActiveWorkForTermination == true
    }

    private func scheduleLock() {
        lockTask?.cancel()
        lockTask = Task { [weak self] in
            while let deadline = self?.timer?.deadline {
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                if isBusy { timer?.use(at: .now) }
                if timer?.isOver(at: .now) == true {
                    lock()
                    return
                }
            }
        }
    }

    /// Another app came to the front.
    private func leave() {
        guard let store else { return }
        store.notes.saveTyping()
        timer?.leave(at: .now)
        scheduleLock()
        #if os(iOS)
        isInFront = false
        tellKeyboard()
        #endif
    }

    private func comeBack() {
        guard let timer else { return }
        if timer.isOver(at: .now) {
            lock()
        } else {
            self.timer?.comeBack(at: .now)
            scheduleLock()
            #if os(iOS)
            isInFront = true
            tellKeyboard()
            #else
            if isShowing { library.dictation?.privateSectionAppeared() }
            #endif
            #if os(iOS)
            Task { await takeIn() }
            #endif
        }
    }

    /// Never removed: the section lives as long as the app.
    private func observeDevice() {
        func on(_ name: Notification.Name, in center: NotificationCenter = .default, _ action: @escaping @MainActor (PrivateSection) -> Void) {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            }
        }
        #if os(iOS)
        on(UIApplication.didEnterBackgroundNotification) { $0.leave() }
        on(UIApplication.willEnterForegroundNotification) { $0.comeBack() }
        on(UIApplication.willTerminateNotification) { $0.store?.notes.saveTyping() }
        // The app switcher shows a picture of the screen as it was.
        on(UIApplication.willResignActiveNotification) { $0.coverUp() }
        on(UIApplication.didBecomeActiveNotification) { $0.cover = nil }
        for name in [UITextView.textDidChangeNotification, UITextField.textDidChangeNotification] { on(name) { $0.used() } }
        #else
        on(NSApplication.didResignActiveNotification) { $0.leave() }
        on(NSApplication.didBecomeActiveNotification) { $0.comeBack() }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            on(name, in: workspace) { $0.lock() }
        }
        on(Notification.Name("com.apple.screenIsLocked"), in: DistributedNotificationCenter.default()) { $0.lock() }
        #endif
    }

    #if os(iOS)
    /// While one of its screens is in front, the keyboard hears so every few seconds: what is typed or dictated then
    /// stays on this iPhone. Should Afterword be killed, that wears off by itself. A dictation that is waiting to be typed
    /// waits for as long as Afterword may be left without the section locking.
    private func tellKeyboard() {
        tellingKeyboard?.cancel()
        tellingKeyboard = nil
        guard let bridge = library.dictationSession?.bridge ?? KeyboardBridge.shared() else { return }
        guard isShowing, store != nil, isInFront else {
            bridge.setPrivateField(until: nil, keepingTextUntil: isShowing && store != nil ? .now + 60 : nil)
            return
        }
        bridge.setPrivateField(until: .now + 30)
        tellingKeyboard = Task {
            while (try? await Task.sleep(for: .seconds(10))) != nil { bridge.setPrivateField(until: .now + 30) }
        }
    }

    private func coverUp() {
        guard store != nil, isShowing, cover == nil,
              let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: PrivateCover())
        window.isHidden = false
        cover = window
    }
    #endif

    // MARK: - New things

    /// Puts what was recorded straight into the section, and what was shared to it, among the rest. Both can come while it is
    /// locked, or be cut off, and then wait sealed until it is unlocked.
    func takeIn() async {
        let previous = takingIn
        let task = Task {
            await previous?.value
            #if os(iOS)
            await UIApplication.shared.withBackgroundTask("Afterword Private") {
                await takeInRecordings()
                await takeInShared()
            }
            #else
            await takeInRecordings()
            #endif
        }
        takingIn = task
        await task.value
    }

    private func takeInRecordings() async {
        guard let store, let session else { return }
        let ids = session.stores.draftIDs().filter { $0 != library.capture.privateRecordingID }
        guard !ids.isEmpty else { return }
        let (saved, problems) = await session.stores.takeInDrafts(ids)
        if !saved.isEmpty {
            library.log.info("Private: took in \(saved.count) recording(s)")
            await store.addedToPrivate(saved)
        }
        guard let problem = problems.first else { return }
        library.log.error("Private: \(problems.count) recording(s) couldn't be taken in: \(problem)")
        alert = AlertMessage(
            title: "Couldn’t Save a Private Recording",
            message: "It’s still on this device, and Afterword tries again the next time Private is unlocked."
        )
    }

    #if os(iOS)
    /// The demo stays away from it: it is Afterword's own, not the demo's.
    private var inbox: ShareInbox? { AfterwordStore.isDemoMode ? nil : .shared }

    private func takeInShared() async {
        guard let inbox, let store, let session else { return }
        let keys = session.stores.keys
        for id in inbox.pendingPrivate() {
            // Locked meanwhile, its opened files are gone. The rest waits for the next time.
            guard self.session?.openedFiles == session.openedFiles else { return }
            let opened = session.openedFiles.appendingPathComponent("Shared-\(id.uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: opened) }
            do {
                try FileManager.default.createDirectory(at: opened, withIntermediateDirectories: false)
                try await store.takeIn(inbox.privateItem(id, with: keys)) { try inbox.open($0, of: id, in: opened, with: keys) }
                inbox.remove(id)
                library.log.info("Private: took in something that was shared")
            } catch {
                library.log.error("Private: something shared couldn't be taken in: \((error as NSError).domain) \((error as NSError).code)")
                guard self.session?.openedFiles == session.openedFiles else { return }
                switch error {
                case SealedFileError.damaged, SealedFileError.unreadableFormat, is AudioImportService.ImportError:
                    // It would fail every time.
                    inbox.remove(id)
                    alert = AlertMessage(title: "Couldn’t Add What Was Shared to Private", message: (error as? AudioImportService.ImportError)?.localizedDescription ?? "It arrived damaged.")
                default: break
                }
            }
        }
    }
    #endif

    // MARK: - Moving

    /// Asks before anything is moved.
    func ask(_ direction: PrivateMove.Direction, recordings: Set<UUID> = [], notes: Set<UUID> = []) {
        guard let source = direction == .intoPrivate ? library : store else { return }
        let captures = PrivateMover.wholeGroups(of: recordings, in: (source.liveRecordings + source.trashedRecordings).map(\.manifest))
        let made = source.notes.binder.notes.values.filter { $0.manifest.recordingID.map(recordings.contains) == true }.map(\.id)
        request = MoveRequest(
            direction: direction, recordings: recordings, notes: notes, otherCaptures: max(0, captures.count - recordings.count),
            hasSubNotes: source.notes.binder.notes.values.contains { $0.parentID.map(notes.contains) == true }, notesOfRecordings: Set(made)
        )
    }

    /// Moves recordings and notes into the section or out of it. A recording takes along every other capture of the same
    /// event, and a note its sub-notes.
    func move(_ direction: PrivateMove.Direction, recordings: Set<UUID> = [], notes: Set<UUID> = []) async {
        guard !isMoving, await unlock(), let store, let mover, !isMoving else { return }
        isMoving = true
        defer { finishMoving() }
        let source = direction == .intoPrivate ? library : store
        do {
            func everything() async throws -> ([UUID], [StoredNote]) {
                let manifests = try await source.repository.listRecordings(includeTrashed: true, includeTombstones: false).map(\.manifest)
                return (
                    PrivateMover.wholeGroups(of: recordings, in: manifests),
                    try source.notes.repository.listNotes(includeTrashed: true)
                        .filter { notes.contains($0.id) || $0.parentID.map(notes.contains) == true }
                )
            }
            source.notes.saveTyping()
            await library.cloudSync?.fetchLatest(inPrivate: direction == .outOfPrivate)
            let (recordingIDs, movedNotes) = try await everything()
            guard !recordingIDs.isEmpty || !movedNotes.isEmpty else { return }
            // Everything has to be on this device first. A download that fails says so itself.
            for id in recordingIDs where await source.ensureLocalAudioDownloaded(for: id) == nil { return }
            for note in movedNotes {
                for attachment in note.attachments where !note.localAttachmentIDs.contains(attachment.id) {
                    _ = try await source.notes.download(attachment.id, note.id)
                }
            }
            await source.stopUsing(Set(recordingIDs))
            try await carryOut(mover.begin(direction, recordings: recordingIDs, notes: movedNotes.map(\.id)), with: mover)
        } catch {
            library.log.error("Private: a move stopped: \(error)")
            alert = AlertMessage(title: "Couldn’t Move Everything", message: Self.message(for: error))
        }
    }

    private var mover: PrivateMover? {
        session.map {
            PrivateMover(
                libraryRoot: library.rootURL, recordings: library.repository, notes: library.notes.repository, stores: $0.stores,
                scratch: $0.openedFiles
            )
        }
    }

    /// Goes on with moves that were interrupted.
    private func finishMoves() async {
        let unfinished = journal.moves().filter { !$0.isDoneHere }
        guard !unfinished.isEmpty, !isMoving, let mover else { return }
        isMoving = true
        defer { finishMoving() }
        for move in unfinished {
            do { try await carryOut(move, with: mover) } catch {
                library.log.error("Private: an interrupted move couldn't be finished: \(error)")
            }
        }
    }

    private func carryOut(_ move: PrivateMove, with mover: PrivateMover) async throws {
        #if os(iOS)
        let done = try await UIApplication.shared.withBackgroundTask("Afterword Private Move") { try await mover.run(move) }
        #else
        let done = try await mover.run(move)
        #endif
        library.log.info("Private: moved \(done.recordings.count) recording(s) and \(done.notes.count) note(s), \(done.direction.rawValue)")
        if let cloud = library.cloudSync {
            // The upload can take a while. Nothing here waits for it.
            Task.detached { await cloud.didMove(done) }
        } else {
            try journal.finish(done)
        }
        await library.notes.reload()
        await library.refreshLibrary()
        await refresh()
    }

    private func finishMoving() {
        isMoving = false
        deleteFilesOfMove()
    }

    /// Also as Afterword quits, whether the move is over or not: it goes on the next time the section is unlocked.
    func deleteFilesOfMove() {
        filesOfMove.forEach { try? FileManager.default.removeItem(at: $0) }
        filesOfMove = []
    }

    private static func message(for error: any Error) -> String {
        switch error as? PrivateMoveError {
        case .fileNotHere: "One of its files isn’t on this device. Nothing was moved."
        case .copyDoesNotMatch: "The copy didn’t match the original, which was kept."
        case .unreadable: "Part of it can’t be read here: its key hasn’t arrived yet, or it’s from a newer Afterword. Nothing was moved."
        case .stillChanging: "It kept changing. Afterword finishes the move the next time Private is unlocked."
        case nil: error.localizedDescription
        }
    }
}

#if os(iOS)
/// Notices every touch in Afterword's windows, and takes none.
private final class TouchObserver: UIGestureRecognizer {
    private static var observers: [TouchObserver] = []
    private var onTouch: () -> Void = {}

    static func watch(_ onTouch: @escaping () -> Void) {
        stopWatching()
        for window in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows) {
            let observer = TouchObserver(target: nil, action: nil)
            observer.onTouch = onTouch
            observer.cancelsTouchesInView = false
            window.addGestureRecognizer(observer)
            observers.append(observer)
        }
    }

    static func stopWatching() {
        for observer in observers { observer.view?.removeGestureRecognizer(observer) }
        observers = []
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouch()
        state = .failed
    }
}
#endif
#endif
