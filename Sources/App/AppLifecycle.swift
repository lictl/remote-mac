import AppKit
import ServiceManagement

/// Role memory, relaunch and launch at login: lifecycle support for the host as a resident service.
enum AppLifecycle {
    enum Role: String { case host, client }

    private static let roleKey = "remotemac.role"
    private static let guidePendingKey = "remotemac.permissionGuidePending"

    /// The remembered role. Only the host is remembered: it must launch at login and return straight
    /// to serving after the system's "Quit & Reopen". The client can be chosen fresh on every launch.
    static var savedRole: Role? {
        get { UserDefaults.standard.string(forKey: roleKey).flatMap(Role.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: roleKey) }
    }

    /// Permission guide in progress (the user restarted the app to grant permissions). If everything
    /// is granted after the restart, this triggers showing the host window as "done" feedback.
    static var permissionGuidePending: Bool {
        get { UserDefaults.standard.bool(forKey: guidePendingKey) }
        set { UserDefaults.standard.set(newValue, forKey: guidePendingKey) }
    }

    /// Quits and reopens this app. Waits until the current process has actually exited before
    /// `open`, so the new launch isn't treated as "already running" and merely reactivate the old process.
    static func relaunch() {
        let path = Bundle.main.bundlePath
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\""
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, path]
        do {
            try p.run()
        } catch {
            NSLog("[RemoteMac] Relaunch failed: \(error)")
            return
        }
        NSApp.terminate(nil)
    }

    // MARK: - Launch at login (SMAppService, macOS 13+)

    enum LoginItemState { case enabled, disabled, needsApproval }

    static var loginItemState: LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .needsApproval
        default: return .disabled
        }
    }

    /// Turns launch at login on/off. If the user must approve it in System Settings › Login Items, opens that pane too. Returns whether the change was submitted.
    @discardableResult
    static func setLaunchAtLogin(_ on: Bool) -> Bool {
        do {
            if on {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
                if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } else if SMAppService.mainApp.status != .notRegistered {
                try SMAppService.mainApp.unregister()
            }
            return true
        } catch {
            NSLog("[RemoteMac] Failed to set launch at login: \(error)")
            return false
        }
    }
}
