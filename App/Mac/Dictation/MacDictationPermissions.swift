#if os(macOS)
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Permission checks and System Settings deep links for push-to-talk. macOS ties Accessibility to
/// the app's code signature, so a stable signing identity keeps the grant across rebuilds.
///
/// Which grant gates what (macOS 26):
/// - **Accessibility** gates the *active* session event tap (`CGEventTapCreate` header: key events
///   reach session taps only for processes "enabled for assistive device access"; an un-permitted
///   tap has its key bits cleared from the mask, or is not created), posting synthetic ⌘V/Space
///   (`kTCCServicePostEvent` is granted through the Accessibility list), and AX insertion.
/// - **Input Monitoring** (`kTCCServiceListenEvent`) gates *listen-only* taps. Push-to-talk uses an
///   active tap, so Accessibility is the one prompt it needs. `MacHotkeyMonitor` verifies after
///   creating the tap that the system kept the key-event bits; if a future macOS also demands
///   Input Monitoring, it logs that and reports `receivesKeyEvents == false`.
@MainActor
enum MacDictationPermissions {
    /// Accessibility (needed for the active event tap, synthetic ⌘V, and AX insertion).
    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    private static var didPromptForAccessibility = false

    /// Shows the system Accessibility prompt (once per launch at most). No-op when already trusted.
    static func promptForAccessibility() {
        guard !AXIsProcessTrusted(), !didPromptForAccessibility else { return }
        didPromptForAccessibility = true
        // `kAXTrustedCheckOptionPrompt` is an imported mutable C global (not concurrency-safe in
        // Swift 6); its value is this string.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Input Monitoring (`CGPreflightListenEventAccess`).
    static var isInputMonitoringGranted: Bool {
        CGPreflightListenEventAccess()
    }

    /// Prompts for Input Monitoring the first time; afterwards macOS only changes it in Settings.
    static func requestInputMonitoring() {
        _ = CGRequestListenEventAccess()
    }

    /// Secure event input is on (a password field, Terminal's Secure Keyboard Entry, some password
    /// managers): event taps receive no keys, so the hotkey can't work until it's off.
    static var isSecureInputActive: Bool {
        IsSecureEventInputEnabled()
    }

    // The Privacy & Security pane (`com.apple.settings.PrivacySecurity.extension`) still declares
    // `com.apple.preference.security` as its legacy identifier and the `Privacy_Accessibility`,
    // `Privacy_ListenEvent`, `Privacy_Microphone`, and `Privacy_AudioCapture` anchors (checked on macOS 26/27 in its
    // Info.plist and TCCServiceList.plist), so the long-standing URL form opens the right list.
    private static let privacyPaneURL = "x-apple.systempreferences:com.apple.preference.security"

    static func openAccessibilitySettings() {
        openPrivacyAnchor("Privacy_Accessibility")
    }

    static func openInputMonitoringSettings() {
        openPrivacyAnchor("Privacy_ListenEvent")
    }

    static func openMicrophoneSettings() {
        openPrivacyAnchor("Privacy_Microphone")
    }

    /// Screen & System Audio Recording, where hearing a call's other side is allowed.
    static func openSystemAudioSettings() {
        openPrivacyAnchor("Privacy_AudioCapture")
    }

    private static func openPrivacyAnchor(_ anchor: String) {
        guard let url = URL(string: "\(privacyPaneURL)?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }
}
#endif
