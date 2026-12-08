#if os(macOS)
import AfterwordCore
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

// CONTRACT (v2.1 Mac push-to-talk). Owner: System agent. API is frozen.

/// Where a dictation is going: taken at key-down (profile, context), again at release (the
/// insertion target), and re-checked just before inserting. `AXUIElement` is an immutable CF
/// reference, so the snapshot crosses threads.
struct MacDictationTarget: @unchecked Sendable {
    var appBundleID: String?
    var appName: String?
    var processID: pid_t?
    var windowTitle: String?
    /// The focused accessibility element, when Accessibility is trusted.
    var element: AXUIElement?
    /// A secure text field (password) has focus, or secure event input is on.
    var isSecure: Bool
    /// Up to `contextLength` characters around the cursor (never from secure fields).
    var textBefore: String?
    var textAfter: String?
    /// Currently selected text when non-empty (for Select-to-Rewrite Edit Mode; never from secure fields).
    var selectedText: String?

    static let unknown = MacDictationTarget(
        appBundleID: nil, appName: nil, processID: nil, windowTitle: nil,
        element: nil, isSecure: false, textBefore: nil, textAfter: nil, selectedText: nil
    )
}

enum MacInsertionOutcome: String, Sendable, Equatable {
    case accessibility
    case paste
}

/// Inserts dictated text into the focused app.
///
/// - `automatic`: Accessibility (`kAXSelectedTextAttribute`) only where it can be verified (the
///   element's value is readable and ends up as expected; never in apps known to fake it:
///   Chromium/Electron, terminals, VS Code family), otherwise paste. Never pastes after a write
///   that may have applied.
/// - Paste: snapshot every pasteboard item/type (an unreadable clipboard is never cleared) →
///   write the text (markers: `PasteboardMarker.pasteItem`) → post ⌘V (the key that types "v" in
///   the current layout, tagged with `MacHotkeyMonitor.syntheticEventUserData`) → restore after a
///   short delay, only if the pasteboard still holds our item (`changeCount`).
/// - The focus read right before writing is the single authority on where text goes: with an
///   expected target, anything else is `.focusChanged`.
/// - One insertion at a time, in call order, and none within `pasteDeliveryWindow` of the
///   previous ⌘V.
/// - Never inserts into secure fields. Never appends a newline or presses Return.
/// - Every AX call runs off the main thread with `AXUIElementSetMessagingTimeout` (~0.25 s), so a
///   hung app can never freeze the HUD or the event tap.
@MainActor
final class MacTextInserter {
    enum InsertionError: LocalizedError, Equatable {
        case secureField
        case accessibilityNotTrusted
        /// The focused app or element is no longer the dictation's target (checked right before writing).
        case focusChanged
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .secureField: "Not inserted into a password field"
            case .accessibilityNotTrusted: "Allow Afterword in System Settings → Privacy & Security → Accessibility"
            case .focusChanged: "Focus changed before insertion"
            case .failed(let reason): reason
            }
        }
    }

    /// How long the pasted text stays on the pasteboard before the user's clipboard comes back.
    /// ⌘V is handled asynchronously by the target: Electron/Chromium apps route the keystroke
    /// through the browser process to a renderer and then read the pasteboard over IPC, which
    /// takes ~20–150 ms on Apple Silicon and more under load (a busy renderer, a big document).
    /// 400 ms leaves a wide margin over that while staying short enough that the user is unlikely
    /// to copy something themselves in the window; and if they do, `changeCount` no longer matches
    /// and the restore is skipped, so their copy is never clobbered.
    static let clipboardRestoreDelay: Duration = .milliseconds(400)

    /// How long after posting ⌘V the next insertion waits before touching the pasteboard or the
    /// focused field. The target reads the pasteboard asynchronously after ⌘V (Electron/Chromium:
    /// ~20–150 ms through the browser process and renderer IPC); replacing it sooner could hand
    /// that app the next utterance instead of this one. 250 ms covers the slow end with ~100 ms to
    /// spare for a loaded machine, stays well inside `clipboardRestoreDelay` (so back-to-back
    /// pastes still keep the user's original snapshot), and is only ever paid by an insertion that
    /// starts within 250 ms of the previous paste (overlapping dictations, Paste Last right after
    /// one), never by the release → insert latency of a lone dictation.
    static let pasteDeliveryWindow: Duration = .milliseconds(250)

    private let log: AppLog
    private var pendingRestore: PendingRestore?
    /// When the last ⌘V was posted (`pasteDeliveryWindow`).
    private var lastPastePostedAt: ContinuousClock.Instant?
    /// An insertion holds the turn from its wait through its ⌘V; later ones queue in call order.
    private var isInserting = false
    private var insertionWaiters: [CheckedContinuation<Void, Never>] = []
    /// A private state table keeps the user's physically held modifiers (a Right Option still down)
    /// out of our events.
    private lazy var eventSource: CGEventSource? = {
        let source = CGEventSource(stateID: .privateState) ?? CGEventSource(stateID: .hidSystemState)
        source?.userData = MacHotkeyMonitor.syntheticEventUserData
        // Don't suppress the user's own keystrokes that follow ours.
        source?.localEventsSuppressionInterval = 0
        return source
    }()

    private struct PendingRestore {
        let snapshot: PasteboardSnapshot
        let changeCount: Int
        let task: Task<Void, Never>
    }

    init(log: AppLog) {
        self.log = log
    }

    /// The frontmost app and (with Accessibility, read off the main thread) its focused element,
    /// window title, secure flag, and nearby text.
    func currentTarget(contextLength: Int = 200) async -> MacDictationTarget {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let secureInput = IsSecureEventInputEnabled()
        var target = MacDictationTarget.unknown
        target.isSecure = secureInput
        describe(app: frontmost, into: &target)
        guard AXIsProcessTrusted() else { return target }

        let fallbackPID = frontmost?.processIdentifier
        let readContext = !secureInput && contextLength > 0
        let focus = await AXWorker.run {
            AXWorker.readFocus(fallbackPID: fallbackPID, contextLength: readContext ? contextLength : 0)
        }
        // Keystrokes go to the AX-focused element's process, which can differ from NSWorkspace's
        // frontmost app (Spotlight-style panels).
        if let pid = focus.processID, pid != target.processID {
            describe(app: NSRunningApplication(processIdentifier: pid), into: &target)
            target.processID = pid
        }
        target.element = focus.element
        target.windowTitle = focus.windowTitle
        target.isSecure = secureInput || focus.isSecureField
        if !target.isSecure {
            target.textBefore = focus.textBefore
            target.textAfter = focus.textAfter
            target.selectedText = focus.selectedText
        }
        return target
    }

    /// Whether `a` and `b` are the same app and the same focused element (CFEqual; no IPC).
    nonisolated func isSameTarget(_ a: MacDictationTarget, _ b: MacDictationTarget) -> Bool {
        guard a.processID == b.processID else { return false }
        switch (a.element, b.element) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return CFEqual(lhs, rhs)
        default:
            return false
        }
    }

    /// Inserts `text` where focus is, but only into `expectedTarget` when one is given.
    ///
    /// The focus is read inside this call, after any wait for the previous paste's delivery and
    /// right before the AX write or the pasteboard change (read again before pasting when an AX
    /// attempt didn't apply), and must match `expectedTarget` each time:
    /// - the same process ID (a target without one can't be matched, so it never inserts), and
    /// - when `expectedTarget.element` is non-nil, a focused element that is `CFEqual` to it (no
    ///   focused element, e.g. the app didn't answer in time, doesn't match). A target recorded
    ///   without an element (its app didn't expose one) matches on the process alone.
    ///
    /// Otherwise it throws `.focusChanged` without touching the pasteboard or the field. With nil
    /// (Paste Last) it inserts wherever focus is. Secure fields and secure input are refused
    /// (`.secureField`) either way, after the target check.
    func insert(
        _ text: String,
        method: MacInsertionMethod,
        restoreClipboard: Bool,
        expectedTarget: MacDictationTarget?
    ) async throws -> MacInsertionOutcome {
        let started = ContinuousClock.now
        // Posting synthetic events (⌘V) and AX writes both need Accessibility.
        guard AXIsProcessTrusted() else { throw InsertionError.accessibilityNotTrusted }
        guard !text.isEmpty else { throw InsertionError.failed("Nothing to insert") }

        // One at a time, in call order: a later insertion never reads focus, writes, or pastes
        // before an earlier one's ⌘V (overlapping dictations, Paste Last during a paste).
        await beginInsertionTurn()
        defer { endInsertionTurn() }
        let waited = try await waitForPasteDelivery()

        // Read after the wait, so a wait always re-validates the target before writing.
        let waitNote = waited ? " after waiting for the previous paste" : ""
        let (focus, pid) = try await readValidatedFocus(expectedTarget, note: waitNote)
        let app = pid.flatMap { NSRunningApplication(processIdentifier: $0) }
        let bundleID = app?.bundleIdentifier ?? "unknown"

        if method == .automatic, let element = focus.element.map({ AXElementRef(element: $0) }) {
            if let reason = Self.accessibilityDenyReason(for: app) {
                log.info("Dictation insert: AX skipped for \(bundleID) (\(reason))")
            } else {
                switch await AXWorker.run({ AXWorker.insertVerified(text, into: element) }) {
                case .verified(let how):
                    log.info(
                        "Dictation insert: accessibility into \(bundleID) (verified: \(how))\(waitNote) "
                            + "in \(Self.milliseconds(since: started)) ms"
                    )
                    return .accessibility
                case .unverified(let reason):
                    // The write may have landed: pasting on top could insert the text twice.
                    log.warning(
                        "Dictation insert: unverified accessibility insertion into \(bundleID) "
                            + "(\(reason)); not pasting on top\(waitNote) in \(Self.milliseconds(since: started)) ms"
                    )
                    return .accessibility
                case .notApplied(let reason):
                    log.info("Dictation insert: AX not applied in \(bundleID) (\(reason)); pasting")
                    // The attempt took time: check again right before the pasteboard changes.
                    if expectedTarget != nil {
                        _ = try await readValidatedFocus(expectedTarget, note: " after the AX attempt")
                    }
                }
            }
        }

        try paste(text, restoreClipboard: restoreClipboard)
        log.info(
            "Dictation insert: paste into \(bundleID)\(waitNote) in \(Self.milliseconds(since: started)) ms "
                + "(restore: \(restoreClipboard))"
        )
        return .paste
    }

    /// Paste Last semantics: `insert(_:method:restoreClipboard:expectedTarget:)` with no target.
    func insert(_ text: String, method: MacInsertionMethod, restoreClipboard: Bool) async throws -> MacInsertionOutcome {
        try await insert(text, method: method, restoreClipboard: restoreClipboard, expectedTarget: nil)
    }

    /// Restores a clipboard snapshot still waiting for its delay now (app quitting). If the last
    /// ⌘V is still inside `pasteDeliveryWindow`, blocks for the rest of it first (at most 250 ms,
    /// only right after a paste), so the target doesn't read the user's clipboard instead.
    func settlePendingRestore() {
        guard let pending = pendingRestore else { return }
        pending.task.cancel()
        if let last = lastPastePostedAt {
            let remaining = last + Self.pasteDeliveryWindow - ContinuousClock.now
            if remaining > .zero {
                let microseconds = remaining.components.seconds * 1_000_000
                    + remaining.components.attoseconds / 1_000_000_000_000
                usleep(useconds_t(clamping: microseconds))
            }
        }
        log.info("Dictation insert: restoring the clipboard now (quitting)")
        finishRestore(changeCount: pending.changeCount)
    }

    /// Reads the focus and refuses (`.focusChanged`, then `.secureField`) unless it's
    /// `expectedTarget` (any focus when nil) and not secure. Returns it with its process.
    private func readValidatedFocus(
        _ expectedTarget: MacDictationTarget?,
        note: String
    ) async throws -> (FocusSnapshot, pid_t?) {
        let fallbackPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let focus = await AXWorker.run {
            AXWorker.readFocus(fallbackPID: fallbackPID, contextLength: 0, includeWindowTitle: false)
        }
        let pid = focus.processID ?? fallbackPID
        if let expectedTarget, !Self.focus(focus, processID: pid, matches: expectedTarget) {
            log.info("Dictation insert: refused (focus changed\(note))")
            throw InsertionError.focusChanged
        }
        if IsSecureEventInputEnabled() || focus.isSecureField {
            log.info("Dictation insert: refused (secure field or secure input)")
            throw InsertionError.secureField
        }
        return (focus, pid)
    }

    /// Whether the focus read at insertion is `target`: the same process and, when the target
    /// recorded a focused element, the same element (CFEqual; no IPC).
    private static func focus(_ focus: FocusSnapshot, processID: pid_t?, matches target: MacDictationTarget) -> Bool {
        guard let expected = target.processID, processID == expected else { return false }
        guard let expectedElement = target.element else { return true }
        guard let element = focus.element else { return false }
        return CFEqual(expectedElement, element)
    }

    // MARK: - Ordering

    private func beginInsertionTurn() async {
        guard isInserting else {
            isInserting = true
            return
        }
        // Resumed by `endInsertionTurn`, which hands the turn over without releasing it.
        await withCheckedContinuation { insertionWaiters.append($0) }
    }

    private func endInsertionTurn() {
        if insertionWaiters.isEmpty {
            isInserting = false
        } else {
            insertionWaiters.removeFirst().resume()
        }
    }

    /// Waits until the previous ⌘V is `pasteDeliveryWindow` old. Holding the insertion turn, no
    /// other paste can happen meanwhile. Returns whether it waited.
    private func waitForPasteDelivery() async throws -> Bool {
        guard let last = lastPastePostedAt else { return false }
        let deadline = last + Self.pasteDeliveryWindow
        guard ContinuousClock.now < deadline else { return false }
        do {
            try await Task.sleep(until: deadline, clock: .continuous)
        } catch {
            throw InsertionError.failed("Insertion cancelled")
        }
        return true
    }

    /// Types one plain space keystroke (a quick Space tap while dictating), tagged so the hotkey
    /// monitor ignores it.
    func typeSpace() {
        guard AXIsProcessTrusted() else {
            log.warning("Dictation: typed space skipped (Accessibility not granted)")
            return
        }
        // No flags: a held Right Option would otherwise make it a non-breaking space.
        postKeystroke(keyCode: CGKeyCode(kVK_Space), flags: [])
    }

    // MARK: - Paste

    /// Synchronous on the main actor from the snapshot through ⌘V: nothing can interleave.
    private func paste(_ text: String, restoreClipboard: Bool) throws {
        let pasteboard = NSPasteboard.general

        // Back-to-back dictations inside the restore window: the pasteboard still holds our
        // previous item, so keep the user's original snapshot instead of snapshotting ourselves.
        var snapshot = pendingRestore.flatMap { pasteboard.changeCount == $0.changeCount ? $0.snapshot : nil }
        if restoreClipboard, snapshot == nil {
            // Nothing is touched before this read succeeds: a clipboard that can't be read is
            // never cleared (restoring an empty snapshot would erase it for good).
            guard let captured = PasteboardSnapshot.capture(pasteboard) else {
                log.warning("Dictation insert: couldn't read the clipboard; not pasting")
                throw InsertionError.failed("Couldn't read the clipboard; not pasted")
            }
            if captured.unreadableTypeCount > 0 {
                // Promised/lazy types the owner didn't provide, and conversions the pasteboard
                // derives itself (plain text always advertises an unreadable
                // `public.utf16-external-plain-text`, re-derived after the restore). Counts only,
                // never contents.
                log.info(
                    "Dictation insert: \(captured.unreadableTypeCount) of \(captured.advertisedTypeCount) "
                        + "clipboard types had no data; restoring the rest"
                )
            }
            snapshot = captured
        }
        // Committed: this write supersedes a restore still waiting (its snapshot is kept above
        // when the pasteboard still held that paste).
        if let pending = pendingRestore {
            pending.task.cancel()
            pendingRestore = nil
        }

        pasteboard.clearContents()
        guard pasteboard.writeObjects([PasteboardMarker.pasteItem(text, restoringClipboard: restoreClipboard)]) else {
            if let snapshot { snapshot.restore(to: pasteboard) }
            throw InsertionError.failed("Couldn't write to the clipboard")
        }
        let ourChangeCount = pasteboard.changeCount

        // Command only: a held Right Option (toggle finished on press) must not make it ⌥⌘V.
        // The left-Command device bit matches a real ⌘ press for apps that look at it.
        postKeystroke(keyCode: Self.keyCodeForV(), flags: Self.commandFlags)
        lastPastePostedAt = .now

        guard let snapshot, restoreClipboard else { return }
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.clipboardRestoreDelay)
            guard !Task.isCancelled else { return }
            self?.finishRestore(changeCount: ourChangeCount)
        }
        pendingRestore = PendingRestore(snapshot: snapshot, changeCount: ourChangeCount, task: task)
    }

    private func finishRestore(changeCount: Int) {
        guard let pending = pendingRestore, pending.changeCount == changeCount else { return }
        pendingRestore = nil
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount == changeCount else {
            log.info("Dictation insert: clipboard changed after paste; not restoring")
            return
        }
        pending.snapshot.restore(to: pasteboard)
    }

    private static let commandFlags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x0000_0008)

    private func postKeystroke(keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = eventSource
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: isDown) else {
                log.error("Dictation: couldn't create a keyboard event")
                return
            }
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: MacHotkeyMonitor.syntheticEventUserData)
            event.post(tap: .cghidEventTap)
        }
    }

    /// The key that types "v" with ⌘ held in the current layout (Dvorak, AZERTY, "Dvorak – QWERTY
    /// ⌘"...), then in the ASCII-capable layout for non-Latin ones, else ANSI V. TIS is main-thread.
    static func keyCodeForV() -> CGKeyCode {
        let sources = [TISCopyCurrentKeyboardLayoutInputSource(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource()]
        let layouts = sources.compactMap { $0?.takeRetainedValue() }.compactMap(KeyboardLayout.init)
        let commandState = UInt32((cmdKey >> 8) & 0xFF)
        for layout in layouts {
            if let code = layout.keyCode(producing: "v", modifierState: commandState)
                ?? layout.keyCode(producing: "v", modifierState: 0) {
                return code
            }
        }
        return CGKeyCode(kVK_ANSI_V)
    }

    // MARK: - App info

    private func describe(app: NSRunningApplication?, into target: inout MacDictationTarget) {
        guard let app else { return }
        target.appBundleID = app.bundleIdentifier
        target.appName = app.localizedName
        target.processID = app.processIdentifier
    }

    /// Apps whose AX text writes can't be trusted (they report success, insert nowhere, or insert
    /// twice): Chromium/Electron, Firefox, terminals, editors with custom text engines.
    static let accessibilityDeniedBundleIDs: Set<String> = [
        // Chromium browsers
        "com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser",
        "company.thebrowser.dia", "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "org.chromium.Chromium",
        "com.openai.atlas", "ai.perplexity.comet",
        // Electron and other web-view apps
        "com.t3tools.t3code", "com.anthropic.claudefordesktop", "com.openai.codex",
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium", "com.exafunction.windsurf",
        "com.tinyspeck.slackmacgap", "com.hnc.Discord", "notion.id", "md.obsidian", "com.figma.Desktop",
        "com.linear", "com.microsoft.teams2", "org.whispersystems.signal-desktop", "com.github.GitHubClient",
        "com.postmanlabs.mac", "com.1password.1password",
        // Firefox family
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly", "app.zen-browser.zen",
        // Terminals
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "co.zeit.hyper",
        // Editors and office suites with their own text engines
        "dev.zed.Zed", "com.sublimetext.4", "com.microsoft.Word", "com.microsoft.Excel",
        "com.microsoft.Powerpoint", "com.microsoft.Outlook", "org.libreoffice.script",
    ]

    static let accessibilityDeniedBundlePrefixes = [
        "com.google.Chrome.", "com.todesktop.", "com.jetbrains.", "dev.warp.", "org.mozilla.", "com.electron.",
    ]

    /// Why AX insertion is skipped for `app`, or nil to try it (with verification).
    private static func accessibilityDenyReason(for app: NSRunningApplication?) -> String? {
        guard let app else { return "unknown app" }
        if let bundleID = app.bundleIdentifier {
            if accessibilityDeniedBundleIDs.contains(bundleID) { return "deny list" }
            if accessibilityDeniedBundlePrefixes.contains(where: bundleID.hasPrefix) { return "deny list" }
        }
        if let bundleURL = app.bundleURL {
            let electron = bundleURL.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
            if FileManager.default.fileExists(atPath: electron.path) { return "Electron" }
        }
        return nil
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}

// MARK: - Pasteboard

/// nspasteboard.org markers on the temporary paste item. This is the one place they're decided.
///
/// - `TransientType` + `ConcealedType` only when the user's clipboard will be restored, so
///   clipboard managers skip the temporary item. Without a restore the text stays as the user's
///   clipboard, so it's left to history tools.
/// - `AutoGeneratedType` always: the user didn't copy it.
/// - The markers are advisory only. This Mac is often driven over Remote Desktop, and remote
///   clipboard sync (like some clipboard managers) can ignore or drop them and carry the item to
///   the other side. Nothing depends on them surviving: whether to restore is decided by
///   `changeCount`, and the restored copy carries no marker.
private enum PasteboardMarker {
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let autoGenerated = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")

    static func pasteItem(_ text: String, restoringClipboard: Bool) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if restoringClipboard {
            item.setData(Data(), forType: transient)
            item.setData(Data(), forType: concealed)
        }
        item.setData(Data(), forType: autoGenerated)
        return item
    }
}

/// Every item and every readable type's data on a pasteboard, in order.
private struct PasteboardSnapshot: Sendable {
    struct Entry: Sendable {
        let type: NSPasteboard.PasteboardType
        let data: Data
    }

    let items: [[Entry]]
    /// Types the pasteboard advertised, and those whose data couldn't be read (promised/lazy data
    /// the owner didn't provide, conversions the pasteboard derives). Those aren't restored.
    let advertisedTypeCount: Int
    let unreadableTypeCount: Int

    /// nil when the read failed as a whole: no item list, or types advertised but none readable.
    /// Restoring such a snapshot would empty the user's clipboard, so the caller must not paste.
    @MainActor
    static func capture(_ pasteboard: NSPasteboard) -> PasteboardSnapshot? {
        guard let pasteboardItems = pasteboard.pasteboardItems else { return nil }
        var items: [[Entry]] = []
        var advertised = 0
        var unreadable = 0
        for item in pasteboardItems {
            var entries: [Entry] = []
            for type in item.types {
                advertised += 1
                if let data = item.data(forType: type) {
                    entries.append(Entry(type: type, data: data))
                } else {
                    unreadable += 1
                }
            }
            if !entries.isEmpty { items.append(entries) }
        }
        if advertised > 0, items.isEmpty { return nil }
        // Types on the pasteboard that no item lists: the item list itself didn't come through.
        if pasteboardItems.isEmpty, let types = pasteboard.types, !types.isEmpty { return nil }
        return PasteboardSnapshot(items: items, advertisedTypeCount: advertised, unreadableTypeCount: unreadable)
    }

    /// Puts the items back exactly: the same items, types, and bytes, with nothing added (a
    /// marker on the restored copy would make clipboard managers ignore the user's own clipboard).
    @MainActor
    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restored = items.map { entries in
            let item = NSPasteboardItem()
            for entry in entries {
                item.setData(entry.data, forType: entry.type)
            }
            return item
        }
        pasteboard.writeObjects(restored)
    }
}

// MARK: - Keyboard layout

/// A `UCKeyboardLayout` from a TIS input source.
private struct KeyboardLayout {
    let data: CFData

    init?(_ source: TISInputSource) {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
    }

    /// The first virtual key code whose unmodified-dead-key translation is `character`.
    func keyCode(producing character: String, modifierState: UInt32) -> CGKeyCode? {
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboardType = UInt32(LMGetKbdType())
        for keyCode in UInt16(0)..<128 {
            var deadKeyState: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(
                layout,
                keyCode,
                UInt16(kUCKeyActionDown),
                modifierState,
                keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                chars.count,
                &length,
                &chars
            )
            if status == noErr, length > 0, String(utf16CodeUnits: chars, count: length) == character {
                return CGKeyCode(keyCode)
            }
        }
        return nil
    }
}

// MARK: - Accessibility (off the main thread)

/// An `AXUIElement` handed to the AX queue (CF references are immutable and thread-safe).
private struct AXElementRef: @unchecked Sendable {
    let element: AXUIElement
}

private struct FocusSnapshot: @unchecked Sendable {
    var processID: pid_t?
    var element: AXUIElement?
    var windowTitle: String?
    var isSecureField = false
    var textBefore: String?
    var textAfter: String?
    var selectedText: String?
}

private enum AXInsertResult: Sendable {
    /// The value (or, for an identical replacement, the caret) ended up as expected.
    case verified(String)
    /// The write may have applied (the value changed unexpectedly, the app didn't answer, or the
    /// value already reads as the result). Never paste on top.
    case unverified(String)
    /// Nothing changed; pasting is safe.
    case notApplied(String)
}

/// Every AX IPC runs on one serial queue with a short messaging timeout, so a hung app only ever
/// stalls this queue (bounded), never the main thread.
private enum AXWorker {
    static let messagingTimeout: Float = 0.25
    /// Don't read whole values bigger than this (UTF-16 units) to verify an AX insert: reading a
    /// huge document twice costs more than pasting.
    static let maxValueLength = 500_000
    static let maxContextFallbackLength = 20_000
    static let maxWebAreaAncestors = 12

    private static let queue: DispatchQueue = {
        let queue = DispatchQueue(label: "com.kmedved.afterword.dictation.ax", qos: .userInteractive)
        queue.async {
            // On the system-wide element this sets the timeout for every element in our process.
            AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), messagingTimeout)
        }
        return queue
    }()

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// Focused element (system-wide, else the fallback app's), its process, window title, secure
    /// flag, and up to `contextLength` UTF-16 units of text on each side of the selection.
    static func readFocus(fallbackPID: pid_t?, contextLength: Int, includeWindowTitle: Bool = true) -> FocusSnapshot {
        let session = AXSession()
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)
        var element = session.element(systemWide, kAXFocusedUIElementAttribute)
        var appElement: AXUIElement?
        if element == nil, let fallbackPID, !session.timedOut {
            let app = AXUIElementCreateApplication(fallbackPID)
            AXUIElementSetMessagingTimeout(app, messagingTimeout)
            appElement = app
            element = session.element(app, kAXFocusedUIElementAttribute)
        }

        var snapshot = FocusSnapshot()
        guard let element else { return snapshot }
        var pid: pid_t = 0
        if AXUIElementGetPid(element, &pid) == .success {
            snapshot.processID = pid
            if appElement == nil {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, messagingTimeout)
                appElement = app
            }
        }
        snapshot.element = element

        let subrole = session.string(element, kAXSubroleAttribute)
        snapshot.isSecureField = subrole == kAXSecureTextFieldSubrole

        if includeWindowTitle {
            let window = session.element(element, kAXWindowAttribute)
                ?? appElement.flatMap { session.element($0, kAXFocusedWindowAttribute) }
            snapshot.windowTitle = window.flatMap { session.string($0, kAXTitleAttribute) }
        }

        if contextLength > 0, !snapshot.isSecureField {
            let ctx = readContext(element, length: contextLength, session: session)
            snapshot.textBefore = ctx.before
            snapshot.textAfter = ctx.after
            snapshot.selectedText = ctx.selected
        }
        return snapshot
    }

    private static func readContext(_ element: AXUIElement, length: Int, session: AXSession) -> (before: String?, after: String?, selected: String?) {
        guard let selection = session.range(element, kAXSelectedTextRangeAttribute), selection.location >= 0 else {
            return (nil, nil, nil)
        }
        let total = session.int(element, kAXNumberOfCharactersAttribute)
        let beforeStart = max(0, selection.location - length)
        let beforeRange = CFRange(location: beforeStart, length: selection.location - beforeStart)
        let afterStart = selection.location + max(0, selection.length)
        let afterLength = total.map { max(0, min(length, $0 - afterStart)) } ?? length
        let afterRange = CFRange(location: afterStart, length: afterLength)

        var before = session.string(element, forRange: beforeRange)
        var after = session.string(element, forRange: afterRange)
        var selected: String? = (selection.length > 0 && selection.length <= 4_000)
            ? session.string(element, kAXSelectedTextAttribute)
            : nil
        if before == nil, after == nil, let total, total <= maxContextFallbackLength,
           let value = session.string(element, kAXValueAttribute) {
            let ns = value as NSString
            let clamp = { (range: CFRange) -> NSRange in
                let start = min(max(0, range.location), ns.length)
                return NSRange(location: start, length: min(max(0, range.length), ns.length - start))
            }
            before = ns.substring(with: clamp(beforeRange))
            after = ns.substring(with: clamp(afterRange))
            if selected == nil, selection.length > 0 && selection.length <= 4_000 {
                selected = ns.substring(with: clamp(selection))
            }
        }
        return (
            before.map { trimSurrogates($0 as NSString) },
            after.map { trimSurrogates($0 as NSString) },
            selected.map { trimSurrogates($0 as NSString) }
        )
    }

    /// A cut through a surrogate pair leaves half a character at the edge; drop it.
    private static func trimSurrogates(_ text: NSString) -> String {
        var range = NSRange(location: 0, length: text.length)
        if range.length > 0, UTF16.isTrailSurrogate(text.character(at: 0)) {
            range.location += 1
            range.length -= 1
        }
        if range.length > 0, UTF16.isLeadSurrogate(text.character(at: range.location + range.length - 1)) {
            range.length -= 1
        }
        return text.substring(with: range)
    }

    /// Sets `kAXSelectedTextAttribute` and verifies through the element's value and selection.
    /// Never reports `notApplied` once the value has changed, or when the replaced selection was
    /// already the inserted text (the value can't show whether the write landed, and a paste
    /// after a write that did would add a second copy), so the caller can't paste on top.
    static func insertVerified(_ text: String, into ref: AXElementRef) -> AXInsertResult {
        let element = ref.element
        let session = AXSession()
        if let role = session.string(element, kAXRoleAttribute), role == webAreaRole {
            return .notApplied("web area")
        }
        if isInsideWebArea(element, session: session) { return .notApplied("inside a web area") }
        if session.timedOut { return .notApplied("app not responding") }

        if let count = session.int(element, kAXNumberOfCharactersAttribute), count > maxValueLength {
            return .notApplied("document too large to verify")
        }
        guard let before = session.string(element, kAXValueAttribute) else {
            return .notApplied(session.timedOut ? "app not responding" : "value not readable")
        }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue else {
            return .notApplied("selected text not settable")
        }
        let beforeText = before as NSString
        let beforeLength = beforeText.length
        let insertedLength = (text as NSString).length
        let selection = session.range(element, kAXSelectedTextRangeAttribute)
        let replacedLength = selection.map { max(0, min($0.length, beforeLength)) } ?? 0
        let expectedLength = beforeLength - replacedLength + insertedLength
        // The text the write replaces: from the value when the range lies inside it, else the
        // selected-text attribute. When it's already `text` (select "Hello." and dictate
        // "Hello."), a write that lands leaves the value unchanged.
        let validSelection = selection.flatMap { range in
            range.location >= 0 && range.length >= 0 && range.location + range.length <= beforeLength ? range : nil
        }
        let replacedText = validSelection.map { beforeText.substring(with: NSRange(location: $0.location, length: $0.length)) }
            ?? session.string(element, kAXSelectedTextAttribute)
        let replacesIdenticalText = replacedText == text

        let error = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
        if error == .cannotComplete { return .unverified("the write timed out; the app may still apply it") }

        // Some apps apply the write a moment later; look again briefly before concluding nothing
        // happened. A write that errored and changed nothing at once isn't retried.
        let delays: [useconds_t] = error == .success ? [0, 15_000, 40_000] : [0]
        for delay in delays {
            if delay > 0 { usleep(delay) }
            let readSession = AXSession()
            guard let after = readSession.string(element, kAXValueAttribute) else {
                // The value vanished mid-write (e.g. the field was replaced); assume it landed.
                return .unverified(readSession.timedOut ? "the value read timed out after the write" : "the value vanished after the write")
            }
            if after != before {
                return (after as NSString).length == expectedLength
                    ? .verified("value changed by the inserted text")
                    : .unverified("the value changed by an unexpected length")
            }
            // Unchanged value after an identical replacement: a landed write moves the caret to
            // the end of the inserted text with nothing selected.
            if replacesIdenticalText, let validSelection,
               let caret = readSession.range(element, kAXSelectedTextRangeAttribute),
               caret.location == validSelection.location + insertedLength, caret.length == 0 {
                return .verified("selection replaced by identical text; caret moved past it")
            }
        }
        if replacesIdenticalText {
            // The value already reads as the intended result whether or not the write landed.
            return .unverified("the selection already held the inserted text; caret not confirmed")
        }
        return .notApplied(error == .success ? "value unchanged" : "write failed (\(error.rawValue))")
    }

    static let webAreaRole = "AXWebArea"

    private static func isInsideWebArea(_ element: AXUIElement, session: AXSession) -> Bool {
        var current = session.element(element, kAXParentAttribute)
        var depth = 0
        while let node = current, depth < maxWebAreaAncestors, !session.timedOut {
            if session.string(node, kAXRoleAttribute) == webAreaRole { return true }
            current = session.element(node, kAXParentAttribute)
            depth += 1
        }
        return false
    }
}

/// One pass of AX reads. After the first timeout every later read is skipped, so a hung app costs
/// one messaging timeout, not one per attribute.
private final class AXSession {
    private(set) var timedOut = false

    private func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        guard !timedOut else { return nil }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if error == .cannotComplete { timedOut = true }
        return error == .success ? value : nil
    }

    func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copy(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    func string(_ element: AXUIElement, _ attribute: String) -> String? {
        guard let value = copy(element, attribute), CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return (value as! CFString) as String
    }

    func int(_ element: AXUIElement, _ attribute: String) -> Int? {
        guard let value = copy(element, attribute), CFGetTypeID(value) == CFNumberGetTypeID() else { return nil }
        var result = 0
        return CFNumberGetValue((value as! CFNumber), .cfIndexType, &result) ? result : nil
    }

    func range(_ element: AXUIElement, _ attribute: String) -> CFRange? {
        guard let value = copy(element, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        var range = CFRange()
        guard AXValueGetType(axValue) == .cfRange, AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return range
    }

    func string(_ element: AXUIElement, forRange range: CFRange) -> String? {
        guard !timedOut, range.location >= 0, range.length >= 0 else { return nil }
        if range.length == 0 { return "" }
        var cfRange = range
        guard let parameter = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var value: CFTypeRef?
        let error = AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value
        )
        if error == .cannotComplete { timedOut = true }
        guard error == .success, let value, CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return (value as! CFString) as String
    }
}
#endif
