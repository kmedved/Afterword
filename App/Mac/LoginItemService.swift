#if os(macOS)
import AppKit
import Combine
import Foundation
import ServiceManagement

/// Wraps `SMAppService.mainApp` so the Mac app can register/unregister as a Launch at Login item.
@MainActor
final class LoginItemService: ObservableObject {
    @Published private(set) var isEnabled: Bool = false
    @Published private(set) var statusDescription: String = "Off"
    @Published private(set) var lastError: String?
    /// True when registered but waiting for the user to approve it in System Settings.
    @Published private(set) var requiresApproval: Bool = false
    private var activationObserver: NSObjectProtocol?

    init() {
        refreshStatus()
        // Approving or removing the login item happens in System Settings; refresh when the user comes back.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshStatus()
            }
        }
    }

    func refreshStatus() {
        let status = SMAppService.mainApp.status
        requiresApproval = status == .requiresApproval
        switch status {
        case .enabled:
            isEnabled = true
            statusDescription = "Enabled"
        case .requiresApproval:
            // Registered: the toggle shows On so it can be used to unregister.
            isEnabled = true
            statusDescription = "Requires approval in System Settings → Login Items"
        case .notFound:
            isEnabled = false
            statusDescription = "Available after installing app"
        case .notRegistered:
            isEnabled = false
            statusDescription = "Off"
        @unknown default:
            isEnabled = false
            statusDescription = "Unknown"
        }
    }

    func setEnabled(_ enabled: Bool) {
        lastError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            lastError = error.localizedDescription
        }
        refreshStatus()
    }
}
#endif
