#if os(macOS)
import AppKit
import Carbon.HIToolbox
import Foundation

// CONTRACT (v2.1 Mac push-to-talk). Owner: System agent. API is frozen.

/// A system-wide keyboard shortcut via Carbon `RegisterEventHotKey` (works without Accessibility).
@MainActor
final class MacGlobalShortcut {
    struct Shortcut: Equatable, Sendable {
        var keyCode: UInt32
        var carbonModifiers: UInt32
        var displayString: String

        /// ⌃⌥⌘V: paste the last dictation.
        static let pasteLastDictation = Shortcut(
            keyCode: UInt32(kVK_ANSI_V),
            carbonModifiers: UInt32(controlKey | optionKey | cmdKey),
            displayString: "⌃⌥⌘V"
        )
    }

    let shortcut: Shortcut
    private let handler: @MainActor () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyID: UInt32?

    init(shortcut: Shortcut, handler: @escaping @MainActor () -> Void) {
        self.shortcut = shortcut
        self.handler = handler
    }

    /// False if the shortcut is taken by another app.
    @discardableResult
    func register() -> Bool {
        if isRegistered { return true }
        guard GlobalHotKeyDispatcher.installHandlerIfNeeded() else { return false }
        let id = GlobalHotKeyDispatcher.nextID()
        var ref: EventHotKeyRef?
        // Exclusive: fail (eventHotKeyExistsErr) instead of silently sharing a combination another
        // app already registered, and keep others from stealing it while we hold it.
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.carbonModifiers,
            EventHotKeyID(signature: GlobalHotKeyDispatcher.signature, id: id),
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive),
            &ref
        )
        guard status == noErr, let ref else { return false }
        hotKeyRef = ref
        hotKeyID = id
        GlobalHotKeyDispatcher.add(self, id: id)
        isRegistered = true
        return true
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let hotKeyID {
            GlobalHotKeyDispatcher.remove(id: hotKeyID)
        }
        hotKeyRef = nil
        hotKeyID = nil
        isRegistered = false
    }

    private(set) var isRegistered = false

    isolated deinit {
        unregister()
    }

    fileprivate func fire() {
        handler()
    }
}

/// One Carbon `kEventHotKeyPressed` handler on the application target for every shortcut,
/// dispatching by `EventHotKeyID.id`.
@MainActor
private enum GlobalHotKeyDispatcher {
    /// 'AfWd'
    nonisolated static let signature: OSType = 0x4166_5764

    private final class WeakShortcut {
        weak var value: MacGlobalShortcut?
        init(_ value: MacGlobalShortcut) { self.value = value }
    }

    private static var shortcuts: [UInt32: WeakShortcut] = [:]
    private static var lastID: UInt32 = 0
    private static var handlerRef: EventHandlerRef?

    static func nextID() -> UInt32 {
        lastID &+= 1
        return lastID
    }

    static func add(_ shortcut: MacGlobalShortcut, id: UInt32) {
        shortcuts[id] = WeakShortcut(shortcut)
    }

    static func remove(id: UInt32) {
        shortcuts[id] = nil
    }

    static func installHandlerIfNeeded() -> Bool {
        if handlerRef != nil { return true }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var ref: EventHandlerRef?
        let status = InstallEventHandler(GetApplicationEventTarget(), hotKeyEventHandler, 1, &eventType, nil, &ref)
        guard status == noErr, let ref else { return false }
        handlerRef = ref
        return true
    }

    static func dispatch(id: UInt32) -> Bool {
        guard let shortcut = shortcuts[id]?.value else { return false }
        shortcut.fire()
        return true
    }
}

/// Carbon delivers application-target events on the main thread.
private func hotKeyEventHandler(_: EventHandlerCallRef?, _ event: EventRef?, _: UnsafeMutableRawPointer?) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == GlobalHotKeyDispatcher.signature else {
        return OSStatus(eventNotHandledErr)
    }
    let id = hotKeyID.id
    if Thread.isMainThread {
        let handled = MainActor.assumeIsolated { GlobalHotKeyDispatcher.dispatch(id: id) }
        return handled ? noErr : OSStatus(eventNotHandledErr)
    }
    Task { @MainActor in _ = GlobalHotKeyDispatcher.dispatch(id: id) }
    return noErr
}
#endif
