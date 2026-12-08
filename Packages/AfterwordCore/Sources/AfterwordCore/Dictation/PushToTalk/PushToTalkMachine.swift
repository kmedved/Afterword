import Foundation

// CONTRACT (v2.1 Mac push-to-talk). Owner: Core agent. Public API is frozen; bodies are stubs to implement.

/// The modifier key that drives push-to-talk on the Mac. `Fn`/Globe is deliberately absent:
/// macOS claims it for its own dictation and the emoji picker.
public enum PushToTalkHotkey: String, Codable, CaseIterable, Sendable, Identifiable {
    case rightOption
    case rightCommand
    case rightControl

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .rightOption: "Right Option (⌥)"
        case .rightCommand: "Right Command (⌘)"
        case .rightControl: "Right Control (⌃)"
        }
    }

    /// macOS virtual key code (`kVK_RightOption` 61, `kVK_RightCommand` 54, `kVK_RightControl` 62).
    public var keyCode: UInt16 {
        switch self {
        case .rightOption: 61
        case .rightCommand: 54
        case .rightControl: 62
        }
    }
}

/// How the hotkey starts and stops a dictation.
public enum PushToTalkActivation: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Hold to talk; a quick tap latches dictation on until the next press.
    case holdOrToggle
    /// Dictate only while the key is held.
    case holdOnly
    /// Each press starts or stops dictation.
    case toggleOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .holdOrToggle: "Hold or Tap"
        case .holdOnly: "Hold to Talk"
        case .toggleOnly: "Tap to Toggle"
        }
    }

    public var shortDescription: String {
        switch self {
        case .holdOrToggle: "Hold to talk, or tap once to start and again to stop"
        case .holdOnly: "Dictate while the key is held"
        case .toggleOnly: "Tap to start, tap again to stop"
        }
    }
}

/// Pure push-to-talk state machine: key events in, capture effects out. No clocks, no I/O.
///
/// Times are seconds on one monotonic clock (the app passes `ProcessInfo.systemUptime`).
///
/// Rules:
/// - Capture starts on the hotkey's press (`startCapture`), so the first word is never clipped.
/// - `holdOrToggle`: releasing before `tapThreshold` latches (keeps capturing); releasing later
///   finishes. The next press of a latched dictation finishes it on the press, and that press's
///   release does nothing (`awaitingRelease`).
/// - `holdOnly`: release finishes; a capture shorter than `minimumUtterance` is cancelled instead.
/// - `toggleOnly`: press starts (latched); the next press finishes.
/// - Chords: another key pressed while the hotkey is held within `chordWindow` of the press cancels
///   the capture (it was a keyboard shortcut) and waits for the release. Later keys are ignored.
///   Keys while latched are ignored.
/// - Escape while capturing cancels.
/// - Hold Space to Mute (when `holdSpaceToMute`): while capturing, a Space press is swallowed;
///   once held `muteHoldThreshold` (reported by `.tick` or `.spaceUp`) it mutes, and its release
///   unmutes. A quicker tap emits `typeSpace` instead. Key repeats are ignored. If the capture ends
///   while Space is down, Space stays swallowed until its release.
/// - `.reset` ends any capture without effects (the controller already stopped it: an error, the
///   maximum length). If the hotkey is still physically down, the machine waits for its release.
public struct PushToTalkMachine: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var activation: PushToTalkActivation
        public var holdSpaceToMute: Bool
        /// A press shorter than this latches (`holdOrToggle`).
        public var tapThreshold: TimeInterval
        /// Space held at least this long mutes.
        public var muteHoldThreshold: TimeInterval
        /// Captures shorter than this are cancelled, not transcribed (`holdOnly`, and a held release).
        public var minimumUtterance: TimeInterval
        /// Another key within this long of the hotkey press makes it a chord (cancel).
        public var chordWindow: TimeInterval

        public init(
            activation: PushToTalkActivation = .holdOrToggle,
            holdSpaceToMute: Bool = true,
            tapThreshold: TimeInterval = 0.30,
            muteHoldThreshold: TimeInterval = 0.20,
            minimumUtterance: TimeInterval = 0.20,
            chordWindow: TimeInterval = 0.60
        ) {
            self.activation = activation
            self.holdSpaceToMute = holdSpaceToMute
            self.tapThreshold = tapThreshold
            self.muteHoldThreshold = muteHoldThreshold
            self.minimumUtterance = minimumUtterance
            self.chordWindow = chordWindow
        }
    }

    public enum Input: Equatable, Sendable {
        case hotkeyDown(at: TimeInterval)
        case hotkeyUp(at: TimeInterval)
        /// Any key other than Space and Escape.
        case otherKeyDown(at: TimeInterval)
        case spaceDown(at: TimeInterval, isRepeat: Bool)
        case spaceUp(at: TimeInterval)
        case escapeDown(at: TimeInterval)
        /// Clock tick while `nextTickDeadline` is set.
        case tick(at: TimeInterval)
        /// The controller ended the capture itself; no effects.
        case reset
    }

    public enum Effect: Equatable, Sendable {
        case startCapture
        /// Stop and transcribe.
        case finishCapture
        /// Stop and discard.
        case cancelCapture
        case mute
        case unmute
        /// A quick Space tap while dictating: type one normal space.
        case typeSpace
    }

    public enum Phase: Equatable, Sendable {
        case idle
        /// Hotkey down and capturing.
        case holding(since: TimeInterval)
        /// Capturing hands-free (toggle). In `toggleOnly` the starting press may still be down.
        case latched
        /// The capture ended while the hotkey is still down; its release does nothing.
        case awaitingRelease
    }

    public var configuration: Configuration
    public private(set) var phase: Phase = .idle
    public private(set) var isMuted: Bool = false

    /// Whether the hotkey is physically down (from `hotkeyDown`/`hotkeyUp`).
    public private(set) var isHotkeyDown: Bool = false

    /// The press that started the current capture while it is still down (the chord rule's
    /// reference time), else nil.
    private var startingPressAt: TimeInterval?
    private var space: SpaceState = .up

    private enum SpaceState: Equatable, Sendable {
        /// Not down, or down but never seen while capturing.
        case up
        /// Pressed while capturing, not yet held `muteHoldThreshold`.
        case pending(since: TimeInterval)
        /// Held past `muteHoldThreshold`: muted until its release.
        case muting
        /// The capture ended while Space was down: swallow it until its release.
        case swallowedUntilRelease
    }

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Holding or latched.
    public var isCapturing: Bool {
        switch phase {
        case .holding, .latched: true
        case .idle, .awaitingRelease: false
        }
    }

    /// Whether the event tap should swallow Space key events now.
    ///
    /// Ask before handling the Space event (down, repeat or up): a Space press seen while
    /// capturing is swallowed through its release, even when the capture ends first.
    public var consumesSpace: Bool {
        if space != .up { return true }
        return configuration.holdSpaceToMute && isCapturing
    }

    /// Whether the event tap should swallow Escape now (while capturing).
    public var consumesEscape: Bool {
        isCapturing
    }

    /// When the controller should send `.tick` (a Space press pending its mute threshold), or nil.
    public var nextTickDeadline: TimeInterval? {
        guard isCapturing, case let .pending(since) = space else { return nil }
        return since + configuration.muteHoldThreshold
    }

    /// Decisions beyond the rules above:
    /// - A second `hotkeyDown` without a `hotkeyUp` (and a `hotkeyUp` while up) is ignored.
    /// - In `toggleOnly` the starting press counts as held for the chord rule until its release.
    /// - The chord window is inclusive: a key exactly `chordWindow` after the press is a chord.
    /// - `finishCapture`/`cancelCapture` imply unmuted: `isMuted` resets without an `unmute`.
    /// - A Space hold whose threshold is first seen on its release (no `.tick`) emits
    ///   `mute` then `unmute`, never `typeSpace`.
    /// - With `holdSpaceToMute` off, Space is never swallowed and a Space press (not a repeat)
    ///   while holding is an ordinary key for the chord rule.
    /// - Stopping a latched dictation has no minimum length (only `holdOnly` and a held release
    ///   cancel short captures).
    public mutating func handle(_ input: Input) -> [Effect] {
        switch input {
        case let .hotkeyDown(at):
            return hotkeyDown(at: at)
        case let .hotkeyUp(at):
            return hotkeyUp(at: at)
        case let .otherKeyDown(at):
            return otherKeyDown(at: at)
        case let .spaceDown(at, isRepeat):
            return spaceDown(at: at, isRepeat: isRepeat)
        case let .spaceUp(at):
            return spaceUp(at: at)
        case .escapeDown:
            guard isCapturing else { return [] }
            return endCapture(with: .cancelCapture)
        case let .tick(at):
            return tick(at: at)
        case .reset:
            _ = endCapture(with: nil)
            return []
        }
    }

    // MARK: Hotkey

    private mutating func hotkeyDown(at time: TimeInterval) -> [Effect] {
        guard !isHotkeyDown else { return [] }
        isHotkeyDown = true
        switch phase {
        case .idle:
            startingPressAt = time
            switch configuration.activation {
            case .holdOrToggle, .holdOnly:
                phase = .holding(since: time)
            case .toggleOnly:
                phase = .latched
            }
            return [.startCapture]
        case .latched:
            // The stopping press; its release does nothing.
            return endCapture(with: .finishCapture)
        case .holding, .awaitingRelease:
            // Unreachable while the hotkey was up; nothing to do.
            return []
        }
    }

    private mutating func hotkeyUp(at time: TimeInterval) -> [Effect] {
        guard isHotkeyDown else { return [] }
        isHotkeyDown = false
        startingPressAt = nil
        switch phase {
        case let .holding(since):
            // Thresholds compare as `since + threshold`, the same sum `nextTickDeadline` uses.
            let tooShort = time < since + configuration.minimumUtterance
            switch configuration.activation {
            case .holdOrToggle:
                if time < since + configuration.tapThreshold {
                    phase = .latched
                    return []
                }
                return endCapture(with: tooShort ? .cancelCapture : .finishCapture)
            case .holdOnly:
                return endCapture(with: tooShort ? .cancelCapture : .finishCapture)
            case .toggleOnly:
                phase = .latched
                return []
            }
        case .awaitingRelease:
            phase = .idle
            return []
        case .idle, .latched:
            return []
        }
    }

    // MARK: Other keys

    private mutating func otherKeyDown(at time: TimeInterval) -> [Effect] {
        guard isCapturing, isHotkeyDown, let pressAt = startingPressAt else { return [] }
        guard time <= pressAt + configuration.chordWindow else { return [] }
        // A keyboard shortcut, not a dictation.
        return endCapture(with: .cancelCapture)
    }

    // MARK: Space

    private mutating func spaceDown(at time: TimeInterval, isRepeat: Bool) -> [Effect] {
        guard !isRepeat else { return [] }
        guard configuration.holdSpaceToMute else {
            return otherKeyDown(at: time)
        }
        guard isCapturing, space == .up else { return [] }
        space = .pending(since: time)
        return []
    }

    private mutating func spaceUp(at time: TimeInterval) -> [Effect] {
        let state = space
        space = .up
        switch state {
        case .up, .swallowedUntilRelease:
            return []
        case let .pending(since):
            guard isCapturing else { return [] }
            if time >= since + configuration.muteHoldThreshold {
                return [.mute, .unmute]
            }
            return [.typeSpace]
        case .muting:
            guard isMuted else { return [] }
            isMuted = false
            return [.unmute]
        }
    }

    private mutating func tick(at time: TimeInterval) -> [Effect] {
        // A tick at exactly `nextTickDeadline` must mute, or the controller would re-arm forever.
        guard isCapturing, case let .pending(since) = space,
              time >= since + configuration.muteHoldThreshold else { return [] }
        space = .muting
        isMuted = true
        return [.mute]
    }

    // MARK: Ending

    /// Ends the capture (emitting `effect`, if any): idle, or `awaitingRelease` while the hotkey
    /// is down. Unmutes silently and keeps a held Space swallowed until its release.
    private mutating func endCapture(with effect: Effect?) -> [Effect] {
        let wasCapturing = isCapturing
        phase = isHotkeyDown ? .awaitingRelease : .idle
        startingPressAt = nil
        isMuted = false
        switch space {
        case .pending, .muting:
            space = .swallowedUntilRelease
        case .up, .swallowedUntilRelease:
            break
        }
        guard wasCapturing, let effect else { return [] }
        return [effect]
    }
}
