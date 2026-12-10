import Foundation
import ServiceManagement

@MainActor
public final class LaunchAtLoginManager: ObservableObject {
    @Published public private(set) var isEnabled: Bool = false
    @Published public private(set) var statusNote: String?

    public var isRunningFromAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    public init() {
        refreshStatus()
    }

    public func refreshStatus() {
        guard isRunningFromAppBundle else {
            isEnabled = false
            statusNote = "Build as Agent Switch.app to enable Launch at Login."
            return
        }

        let status = SMAppService.mainApp.status
        isEnabled = (status == .enabled)
        switch status {
        case .enabled:
            statusNote = nil
        case .requiresApproval:
            statusNote = "Approval required in System Settings → General → Login Items."
        case .notRegistered, .notFound:
            statusNote = nil
        @unknown default:
            statusNote = nil
        }
    }

    public func setEnabled(_ enable: Bool) {
        guard isRunningFromAppBundle else {
            isEnabled = false
            statusNote = "Launch at Login requires running from Agent Switch.app."
            return
        }

        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            statusNote = nil
        } catch {
            statusNote = "Unable to update Login Item: \(error.localizedDescription)"
        }
        refreshStatus()
    }
}
