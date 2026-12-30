#if os(macOS)
import AfterwordCore
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
#if AFTERWORD_OWNER_BUILD
import IOKit.hid
#endif

/// Global push-to-talk key monitor: a session-level `CGEventTap` (active, so it can swallow Space
/// and Escape while dictating) on the main run loop.
///
/// - `flagsChanged` for the hotkey's own key code → `hotkeyDown` / `hotkeyUp` (side-specific
///   device flag). A press while other modifiers are held is not reported (it's a shortcut).
///   Another modifier newly pressed while a reported press is held → `otherKeyDown` (a chord).
/// - `keyDown`/`keyUp` → `spaceDown(isRepeat:)`, `spaceUp`, `escapeDown`, `otherKeyDown`.
///   Escape reaches `handler` once per press (its initial key-down); the answer is applied to that
///   press's repeats and its key-up. Space reaches it on every down, repeat, and up.
/// - The callback does no work beyond calling `handler` (which must be quick) and returns the
///   event or nil when `handler` returns true for Space/Escape. Modifier events are never swallowed.
/// - Events Afterword posts itself (tagged with `syntheticEventUserData`) are ignored.
/// - Re-enables itself on `tapDisabledByTimeout` / `tapDisabledByUserInput`.
/// - A held hotkey is reconciled with the window server's modifier state (every 250 ms while held,
///   and after the tap is re-enabled), so a release the tap never saw (Secure Keyboard Entry, a
///   dropped event) still reports `hotkeyUp`.
/// - Requires Accessibility (an active tap). `start()` returns false without it.
@MainActor
final class MacHotkeyMonitor {
    enum Event: Equatable, Sendable {
        case hotkeyDown
        case hotkeyUp(physical: Bool)
        case otherKeyDown
        case spaceDown(isRepeat: Bool)
        case spaceUp
        case escapeDown
    }

    /// `kCGEventSourceUserData` value on every event Afterword posts (⌘V, a typed space).
    nonisolated static let syntheticEventUserData: Int64 = 0x4166_7477

    /// Takes effect immediately while running (a hotkey held at the switch is reported released).
    var hotkey: PushToTalkHotkey {
        didSet {
            guard hotkey != oldValue else { return }
            hotkeyDidChange(from: oldValue)
        }
    }

    /// Called synchronously inside the tap with `ProcessInfo.systemUptime`; return true to swallow
    /// (honored for Space and Escape only).
    var handler: ((Event, TimeInterval) -> Bool)?
    /// Called when the tap stops delivering for good (e.g. permission revoked).
    var onFailure: ((String) -> Void)?

    private(set) var isRunning = false
    /// False when macOS created the tap but stripped key-down/up from its mask (it then delivers
    /// only modifier changes: the hotkey works, but Space-to-mute, Escape, and chord detection
    /// don't). Means a newer macOS wants Input Monitoring too; see `MacDictationPermissions`.
    private(set) var receivesKeyEvents = true
    private let log: AppLog

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var healthTask: Task<Void, Never>?
    private var hotkeyState: HotkeyState = .up
    /// The swallow decision for the Escape press in progress, made on its initial key-down and
    /// applied to its repeats and key-up (a repeat never re-asks, so an Escape held past the
    /// cancel it caused stays swallowed through its release).
    private var swallowingEscape = false
    /// Modifier flags of the last `flagsChanged` event, to tell which modifier was just pressed.
    private var lastModifierFlags: UInt64 = 0
    /// The modifier state tables have shown the current hotkey press down, so they track it and
    /// can be trusted to report its release (see `reconcileHotkeyWithCurrentFlags`).
    private var hotkeySeenInStateTables = false

    private enum HotkeyState {
        case up
        /// Down and reported.
        case down
        /// Down as part of a shortcut (other modifiers held); neither press nor release reported.
        case suppressed
    }

    init(hotkey: PushToTalkHotkey, log: AppLog) {
        self.hotkey = hotkey
        self.log = log
    }

    isolated deinit {
        healthTask?.cancel()
        tearDownTap()
    }

    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        guard AXIsProcessTrusted() else {
            log.warning("Hotkey: event tap not started (Accessibility not granted)")
            return false
        }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: Self.eventMask,
            callback: hotkeyEventTapCallback,
            userInfo: userInfo
        ) else {
            log.error(
                "Hotkey: CGEvent.tapCreate failed (accessibility=\(AXIsProcessTrusted()), "
                    + "inputMonitoring=\(CGPreflightListenEventAccess()))"
            )
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            log.error("Hotkey: could not create the event tap run loop source")
            return false
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        runLoopSource = source
        resetKeyState()
        isRunning = true

        switch Self.sessionTapKeepsKeyEvents() {
        case false?:
            receivesKeyEvents = false
            log.warning(
                "Hotkey: macOS withheld key-down/up events from the tap (modifier changes only); "
                    + "inputMonitoring=\(CGPreflightListenEventAccess())"
            )
        case true?, nil:
            receivesKeyEvents = true
        }
        log.info("Hotkey: event tap started (\(hotkey.rawValue))")
        return true
    }

    func stop() {
        let wasRunning = isRunning
        healthTask?.cancel()
        healthTask = nil
        tearDownTap()
        isRunning = false
        resetKeyState()
        if wasRunning {
            log.info("Hotkey: event tap stopped")
        }
    }

    private func resetKeyState() {
        hotkeyState = .up
        swallowingEscape = false
        lastModifierFlags = 0
        hotkeySeenInStateTables = false
    }

    // MARK: - Tap events (main thread, inside the tap callback)

    /// Returns true to swallow the event.
    fileprivate func handleTap(_ input: TapInput) -> Bool {
        switch input.kind {
        case .disabledByTimeout:
            reenableTap(reason: "timeout")
            return false
        case .disabledByUserInput:
            reenableTap(reason: "user input")
            return false
        case .other:
            return false
        case .flagsChanged, .keyDown, .keyUp:
            break
        }
        guard isRunning, !input.isSynthetic else { return false }
        let now = ProcessInfo.processInfo.systemUptime

        switch input.kind {
        case .flagsChanged:
            handleFlagsChanged(keyCode: input.keyCode, flags: input.flags, at: now)
            return false
        case .keyDown:
            switch input.keyCode {
            case Self.spaceKeyCode:
                return emit(.spaceDown(isRepeat: input.isRepeat), at: now)
            case Self.escapeKeyCode:
                // Asked once per press; repeats reuse the answer (and aren't new presses).
                if !input.isRepeat {
                    swallowingEscape = emit(.escapeDown, at: now)
                }
                return swallowingEscape
            default:
                // A held key's repeats aren't new presses.
                if !input.isRepeat {
                    _ = emit(.otherKeyDown, at: now)
                }
                return false
            }
        case .keyUp:
            switch input.keyCode {
            case Self.spaceKeyCode:
                return emit(.spaceUp, at: now)
            case Self.escapeKeyCode:
                let swallow = swallowingEscape
                swallowingEscape = false
                return swallow
            default:
                return false
            }
        case .disabledByTimeout, .disabledByUserInput, .other:
            return false
        }
    }

    private func handleFlagsChanged(keyCode: UInt16, flags: UInt64, at now: TimeInterval) {
        let spec = HotkeyFlags(hotkey)
        let isDown = spec.isDown(flags)
        let previousFlags = lastModifierFlags
        lastModifierFlags = flags
        guard keyCode == hotkey.keyCode else {
            // Another modifier changed. Its flags carry the full modifier state, so a hotkey we
            // think is down but whose bit is clear was released while we missed the event.
            if hotkeyState != .up, !isDown {
                releaseHotkey(at: now)
                return
            }
            // A modifier pressed while the hotkey is held is a chord (⌥⇧K), the same as a key:
            // without this, Shift then a quick hotkey release would latch the microphone.
            if hotkeyState == .down, spec.otherModifierPressed(flags, previous: previousFlags) {
                _ = emit(.otherKeyDown, at: now)
            }
            return
        }
        switch (hotkeyState, isDown) {
        case (.up, true):
            // Sampled now in case the tables already show the press; otherwise the first periodic
            // check that sees it down confirms them.
            hotkeySeenInStateTables = stateTablesShowHotkeyDown()
            if spec.otherModifiersHeld(flags) {
                hotkeyState = .suppressed
            } else {
                hotkeyState = .down
                _ = emit(.hotkeyDown, at: now)
            }
            checkHealthWhileHeld()
        case (.down, false), (.suppressed, false):
            releaseHotkey(at: now, physical: true)
        case (.down, true), (.suppressed, true), (.up, false):
            // Repeated down (or a release we never saw pressed): nothing new.
            break
        }
    }

    // Recovered releases can finish a dictation, but can never authorize a send.
    private func releaseHotkey(at now: TimeInterval, physical: Bool = false) {
        let wasReported = hotkeyState == .down
        hotkeyState = .up
        if wasReported {
            _ = emit(.hotkeyUp(physical: physical), at: now)
        }
    }

    private func emit(_ event: Event, at time: TimeInterval) -> Bool {
        handler?(event, time) ?? false
    }

    private func hotkeyDidChange(from oldValue: PushToTalkHotkey) {
        // The state tracked the old key; report it released so the machine never sticks.
        if hotkeyState != .up {
            releaseHotkey(at: ProcessInfo.processInfo.systemUptime)
        }
        hotkeyState = .up
        if isRunning {
            log.info("Hotkey: changed \(oldValue.rawValue) → \(hotkey.rawValue)")
        }
    }

    /// Whether the window server's modifier state shows the hotkey down: the combined session
    /// table (everything posted to this login session) or the HID system table (the physical
    /// keyboard). Either one is enough, so a release is only inferred when both say up.
    private func stateTablesShowHotkeyDown() -> Bool {
        let spec = HotkeyFlags(hotkey)
        return spec.isDown(CGEventSource.flagsState(.combinedSessionState).rawValue)
            || spec.isDown(CGEventSource.flagsState(.hidSystemState).rawValue)
    }

    /// Settles a hotkey we think is held against the live modifier state, for a release the tap
    /// never delivered (Secure Keyboard Entry can hide it while the tap stays enabled; a disabled
    /// tap drops it).
    ///
    /// - `afterEventLoss` (the tap was just re-enabled; events were lost): release whenever the
    ///   state tables say up.
    /// - Periodic (nothing known to be lost): release only once the tables have shown this press
    ///   down. Remote-control tools can post modifiers the tables never record; trusting an "up"
    ///   from tables that never saw the press would end every remote dictation at the first poll.
    private func reconcileHotkeyWithCurrentFlags(afterEventLoss: Bool) {
        guard hotkeyState != .up else { return }
        if stateTablesShowHotkeyDown() {
            hotkeySeenInStateTables = true
            return
        }
        guard afterEventLoss || hotkeySeenInStateTables else { return }
        log.warning(
            "Hotkey: release not delivered to the tap (\(afterEventLoss ? "tap was disabled" : "secure input or a dropped event")); "
                + "reported from the modifier state"
        )
        releaseHotkey(at: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: - Tap lifecycle

    private func reenableTap(reason: String) {
        guard isRunning, let tap else { return }
        guard AXIsProcessTrusted() else {
            failLater("Accessibility permission was turned off")
            return
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        guard CGEvent.tapIsEnabled(tap: tap) else {
            failLater("The keyboard event tap could not be re-enabled after \(reason)")
            return
        }
        log.warning("Hotkey: event tap disabled by \(reason); re-enabled")
        reconcileHotkeyWithCurrentFlags(afterEventLoss: true)
    }

    /// Every 250 ms while the hotkey is held: how long a missed release can keep the microphone open.
    private func checkHealthWhileHeld() {
        healthTask?.cancel()
        healthTask = Task { @MainActor [weak self] in
            while (try? await Task.sleep(for: .milliseconds(250))) != nil, let self, self.hotkeyState != .up {
                self.checkHealth()
            }
        }
    }

    /// Catches a revoked permission, a tap that went away without a disable event, and a held
    /// hotkey whose release never arrived. The controller's 2 s poll calls it too.
    func checkHealth() {
        guard isRunning, let tap else { return }
        guard AXIsProcessTrusted() else {
            fail("Accessibility permission was turned off")
            return
        }
        guard CFMachPortIsValid(tap) else {
            fail("The keyboard event tap was invalidated")
            return
        }
        if !CGEvent.tapIsEnabled(tap: tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
            guard CGEvent.tapIsEnabled(tap: tap) else {
                fail("The keyboard event tap could not be re-enabled")
                return
            }
            log.warning("Hotkey: event tap found disabled; re-enabled")
            reconcileHotkeyWithCurrentFlags(afterEventLoss: true)
            return
        }
        reconcileHotkeyWithCurrentFlags(afterEventLoss: false)
    }

    /// Not from inside the tap callback that is being torn down.
    private func failLater(_ reason: String) {
        Task { @MainActor [weak self] in self?.fail(reason) }
    }

    private func fail(_ reason: String) {
        guard isRunning else { return }
        log.error("Hotkey: event tap stopped for good: \(reason)")
        stop()
        onFailure?(reason)
    }

    private func tearDownTap() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
    }

    // MARK: - Constants

    private static let spaceKeyCode: UInt16 = 49
    private static let escapeKeyCode: UInt16 = 53

    private static var eventMask: CGEventMask {
        (1 << CGEventType.flagsChanged.rawValue) | keyEventMask
    }

    private static var keyEventMask: CGEventMask {
        (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
    }

    /// Whether our newest active session tap still has key-down/up in its mask (the system clears
    /// bits the process isn't permitted to see). Nil when it can't tell.
    private static func sessionTapKeepsKeyEvents() -> Bool? {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return nil }
        var taps = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &taps, &count) == .success else { return nil }
        let pid = getpid()
        let ours = taps.prefix(Int(count)).filter {
            $0.tappingProcess == pid && $0.options == .defaultTap && $0.tapPoint == .cgSessionEventTap
        }
        guard let newest = ours.max(by: { $0.eventTapID < $1.eventTapID }) else { return nil }
        return newest.eventsOfInterest & keyEventMask == keyEventMask
    }
}

/// Side-specific modifier bits for a hotkey (IOKit `NX_DEVICE*KEYMASK`).
private struct HotkeyFlags {
    let device: UInt64
    let oppositeDevice: UInt64
    let generic: CGEventFlags

    private static let leftControl: UInt64 = 0x0000_0001 // NX_DEVICELCTLKEYMASK
    private static let leftShift: UInt64 = 0x0000_0002 // NX_DEVICELSHIFTKEYMASK
    private static let rightShift: UInt64 = 0x0000_0004 // NX_DEVICERSHIFTKEYMASK
    private static let leftCommand: UInt64 = 0x0000_0008 // NX_DEVICELCMDKEYMASK
    private static let rightCommand: UInt64 = 0x0000_0010 // NX_DEVICERCMDKEYMASK
    private static let leftOption: UInt64 = 0x0000_0020 // NX_DEVICELALTKEYMASK
    private static let rightOption: UInt64 = 0x0000_0040 // NX_DEVICERALTKEYMASK
    private static let rightControl: UInt64 = 0x0000_2000 // NX_DEVICERCTLKEYMASK

    init(_ hotkey: PushToTalkHotkey) {
        switch hotkey {
        case .rightOption:
            (device, oppositeDevice, generic) = (Self.rightOption, Self.leftOption, .maskAlternate)
        case .rightCommand:
            (device, oppositeDevice, generic) = (Self.rightCommand, Self.leftCommand, .maskCommand)
        case .rightControl:
            (device, oppositeDevice, generic) = (Self.rightControl, Self.leftControl, .maskControl)
        }
    }

    func isDown(_ flags: UInt64) -> Bool {
        if flags & (device | oppositeDevice) != 0 {
            return flags & device != 0
        }
        // Keyboards (and remote-control tools) that don't report side-specific bits.
        return flags & generic.rawValue != 0
    }

    /// Command, Control, Shift, Fn, or the same modifier's other side (Caps Lock doesn't count).
    func otherModifiersHeld(_ flags: UInt64) -> Bool {
        flags & otherGeneric != 0 || flags & oppositeDevice != 0
    }

    /// Whether one of the modifiers `otherModifiersHeld` counts went down between `previous` and
    /// `flags`. Side-specific bits catch a second key of a kind already held (the other Shift, the
    /// hotkey's other side) when the keyboard reports them.
    func otherModifierPressed(_ flags: UInt64, previous: UInt64) -> Bool {
        let others = otherGeneric | (Self.allDeviceBits & ~device)
        return flags & ~previous & others != 0
    }

    private var otherGeneric: UInt64 {
        CGEventFlags([.maskCommand, .maskControl, .maskShift, .maskAlternate, .maskSecondaryFn])
            .subtracting(generic).rawValue
    }

    private static let allDeviceBits = leftControl | leftShift | rightShift | leftCommand | rightCommand
        | leftOption | rightOption | rightControl
}

/// The parts of a tap event the monitor needs, read synchronously in the callback.
private struct TapInput: Sendable {
    enum Kind: Sendable {
        case flagsChanged
        case keyDown
        case keyUp
        case disabledByTimeout
        case disabledByUserInput
        case other
    }

    let kind: Kind
    let keyCode: UInt16
    let flags: UInt64
    let isRepeat: Bool
    let isSynthetic: Bool

    init(type: CGEventType, event: CGEvent) {
        switch type {
        case .flagsChanged: kind = .flagsChanged
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .tapDisabledByTimeout: kind = .disabledByTimeout
        case .tapDisabledByUserInput: kind = .disabledByUserInput
        default: kind = .other
        }
        switch kind {
        case .flagsChanged, .keyDown, .keyUp:
            keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            flags = event.flags.rawValue
            isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            isSynthetic = event.getIntegerValueField(.eventSourceUserData) == MacHotkeyMonitor.syntheticEventUserData
        case .disabledByTimeout, .disabledByUserInput, .other:
            keyCode = 0
            flags = 0
            isRepeat = false
            isSynthetic = false
        }
    }
}

/// The tap's run loop source is on the main run loop, so this runs on the main thread.
private func hotkeyEventTapCallback(
    proxy _: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo, Thread.isMainThread else { return Unmanaged.passUnretained(event) }
    let input = TapInput(type: type, event: event)
    let monitor = Unmanaged<MacHotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
    let swallow = MainActor.assumeIsolated { monitor.handleTap(input) }
    return swallow ? nil : Unmanaged.passUnretained(event)
}

#if AFTERWORD_OWNER_BUILD
/// The Mic Mini sends a brief volume-key pulse for each press of the transmitter's
/// link button. Take only the receiver's consumer controls, never its audio or a keyboard.
@MainActor
final class MacDJIMicButton {
    typealias Action = @MainActor (Int) async -> Void
    private let manager = IOHIDManagerCreate(nil, 0)
    private let begin: () -> Action
    private let log: AppLog
    private var down = Set<UInt32>()
    private var count = 0
    private var action: Action?
    private var pending: Task<Void, Never>?

    init(log: AppLog, begin: @escaping () -> Action) {
        self.log = log
        self.begin = begin
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDVendorIDKey: 0x2ca3, kIOHIDProductIDKey: 0x4011,
            kIOHIDPrimaryUsagePageKey: 0x0c, kIOHIDPrimaryUsageKey: 1
        ] as CFDictionary)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, result, _, _ in
            guard let context else { return }
            let button = Unmanaged<MacDJIMicButton>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                if result == kIOReturnSuccess { button.log.info("DJI Mic Mini button connected") }
                else { button.log.warning("DJI Mic Mini button unavailable (\(result))") }
            }
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, _ in
            guard let context else { return }
            let button = Unmanaged<MacDJIMicButton>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { button.cancel() }
        }, context)
        IOHIDManagerRegisterInputValueCallback(manager, { context, result, _, value in
            guard let context else { return }
            let element = IOHIDValueGetElement(value)
            let usage = IOHIDElementGetUsage(element)
            guard IOHIDElementGetUsagePage(element) == 0x0c, usage == 0xe9 || usage == 0xea else { return }
            let pressed = IOHIDValueGetIntegerValue(value) != 0
            let button = Unmanaged<MacDJIMicButton>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                guard result == kIOReturnSuccess else { button.cancel(); return }
                button.edge(usage, pressed: pressed)
            }
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if result != kIOReturnSuccess { log.warning("DJI Mic Mini button open failed (\(result))") }
    }

    isolated deinit {
        cancel()
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager, 0)
    }

    private func cancel() {
        pending?.cancel()
        action = nil
        down.removeAll()
        count = 0
    }

    private func edge(_ usage: UInt32, pressed: Bool) {
        if pressed {
            guard down.insert(usage).inserted, down.count == 1 else { return }
            pending?.cancel()
            if count == 0 { action = begin() }
            count += 1
            return
        }
        guard down.remove(usage) != nil, down.isEmpty else { return }
        // The Mic Mini delivered a steady triple tap 560 and 620 ms apart on the Studio.
        // Wait a little longer before Send so a third tap can still select Undo.
        let taps = count
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(taps == 2 ? 900 : 750))
            guard !Task.isCancelled, let self else { return }
            let perform = action
            action = nil
            count = 0
            if taps <= 3 { await perform?(taps) }
        }
    }
}
#endif
#endif
