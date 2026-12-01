#if os(macOS)
import Combine
import Foundation
import ServiceManagement

/// Wraps `SMAppService.mainApp` so the Mac app can register/unregister as a Launch at Login item.
@MainActor
final class LoginItemService: ObservableObject {
    @Published private(set) var isEnabled: Bool = false
    @Published private(set) var statusDescription: String = "Off"
    @Published private(set) var lastError: String?

    init() {
        refreshStatus()
    }

    func refreshStatus() {
        let status = SMAppService.mainApp.status
        switch status {
        case .enabled:
            isEnabled = true
            statusDescription = "Enabled"
        case .requiresApproval:
            isEnabled = false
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
