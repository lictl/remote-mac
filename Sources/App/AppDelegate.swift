import AppKit

/// Top-level delegate of the single app: on launch it shows the **role picker** (client / host),
/// then starts the matching controller. Both roles in one: one install, one set of permissions,
/// one bundle. The internals (crypto/framing/audio/protocol) are shared anyway.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var roleWindow: NSWindow!
    private var host: HostController?
    private var client: ClientController?
    /// The app is being replaced (automatic update): the role is stopped; don't quit because the
    /// last window closed, AppUpdater ends the process itself.
    private var installingUpdate = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Role source: env (REMOTEMAC_ROLE=host/client) > remembered host role > role picker.
        // A remembered host = resident service: after launch at login or the system's "quit and
        // reopen" it silently returns to serving from the menu bar.
        // Unit tests use this app as their host: start no role (otherwise a remembered host would
        // actually start serving and add a menu bar item during tests).
        if AppDelegate.isRunningUnitTests { return }
        startLaunchRole()

        let updates = UpdateController.shared
        updates.quiesce = { [weak self] in self?.quiesceForUpdate() }
        updates.resume = { [weak self] in self?.resumeAfterFailedUpdate() }
        updates.startAutomaticChecks()
    }

    private func startLaunchRole() {
        switch AppDelegate.launchRole {
        case .host:   startHost(showWindow: false)
        case .client: startClient()
        case nil:     showRolePicker()
        }
    }

    static var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// The role to enter at launch (main.swift also uses it to set the activation policy early, so the host doesn't flash a Dock icon).
    static var launchRole: AppLifecycle.Role? {
        if isRunningUnitTests { return nil }
        switch ProcessInfo.processInfo.environment["REMOTEMAC_ROLE"] {
        case "host":   return .host
        case "client": return .client
        default:       return AppLifecycle.savedRole
        }
    }

    // MARK: - Role picker

    private func showRolePicker() {
        if roleWindow == nil {
            let w: CGFloat = 420, h: CGFloat = 230
            roleWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            roleWindow.title = "RemoteMac"
            roleWindow.isReleasedWhenClosed = false

            let title = NSTextField(labelWithString: String(localized: "Use this Mac as"))
            title.font = .systemFont(ofSize: 16, weight: .semibold)
            title.alignment = .center
            title.frame = NSRect(x: 0, y: h - 52, width: w, height: 24)
            roleWindow.contentView?.addSubview(title)

            let clientBtn = makeRoleButton(String(localized: "Controller"), String(localized: "Control another Mac remotely"), #selector(pickClient), y: h - 132)
            roleWindow.contentView?.addSubview(clientBtn)
            let hostBtn = makeRoleButton(String(localized: "Host"), String(localized: "Share this screen and let it be controlled"), #selector(pickHost), y: 28)
            roleWindow.contentView?.addSubview(hostBtn)
        }
        roleWindow.center()
        roleWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeRoleButton(_ name: String, _ subtitle: String, _ action: Selector, y: CGFloat) -> NSButton {
        let b = NSButton(title: "", target: self, action: action)
        b.bezelStyle = .regularSquare
        b.frame = NSRect(x: 40, y: y, width: 340, height: 64)
        let para = NSMutableParagraphStyle(); para.alignment = .center; para.lineSpacing = 3
        let s = NSMutableAttributedString(string: name + "\n",
            attributes: [.font: NSFont.systemFont(ofSize: 16, weight: .semibold), .paragraphStyle: para])
        s.append(NSAttributedString(string: subtitle,
            attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: para]))
        b.attributedTitle = s
        return b
    }

    @objc private func pickClient() { startClient() }
    @objc private func pickHost() { startHost(showWindow: true) }

    private func startClient() {
        roleWindow?.orderOut(nil)
        NSApp.setActivationPolicy(.regular)
        let c = ClientController(); client = c
        c.onSwitchRole = { [weak self] in self?.switchRole() }
        c.start()
    }
    /// Host: remember the role and run as a menu bar app (no Dock icon).
    private func startHost(showWindow: Bool) {
        roleWindow?.orderOut(nil)
        AppLifecycle.savedRole = .host
        NSApp.setActivationPolicy(.accessory)
        let hc = HostController(); host = hc
        hc.onSwitchRole = { [weak self] in self?.switchRole() }
        hc.start(showWindow: showWindow)
    }

    /// Returns from the current role to the picker: stop and release the current role, then show
    /// the role picker again (the controller has already ordered out its own window).
    /// Leaving the host role = no longer resident: forget the role and disable launch at login
    /// (otherwise a role picker would pop up at login).
    private func switchRole() {
        if host != nil {
            AppLifecycle.savedRole = nil
            AppLifecycle.setLaunchAtLogin(false)
        }
        host?.stop(); host = nil
        client?.stop(); client = nil
        NSApp.setActivationPolicy(.regular)
        showRolePicker()
    }

    // MARK: - Automatic updates

    /// Before the app is replaced: stop the current role (end the session, stop streaming) and
    /// hide the role picker. The host role stays remembered, so the new version starts straight
    /// back into the menu bar service.
    private func quiesceForUpdate() {
        installingUpdate = true
        host?.stop(); host = nil
        client?.stop(); client = nil
        roleWindow?.orderOut(nil)
    }

    /// The install failed and the old app is still running: re-enter a role using the launch rules.
    private func resumeAfterFailedUpdate() {
        installingUpdate = false
        startLaunchRole()
    }

    // MARK: - Lifecycle (dispatched by the chosen role)

    func applicationWillTerminate(_ notification: Notification) {
        host?.stop()
        client?.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // The host stays resident (closing the window doesn't quit; it keeps streaming in the
        // background); the client doesn't (closing the connect window quits); with no role chosen, closing quits.
        // While an update is being installed, never quit here: AppUpdater ends the process itself.
        if installingUpdate { return false }
        if let host { return !host.staysResidentOnWindowClose }
        if let client { return !client.staysResidentOnWindowClose }
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // The host lives in the menu bar: reopening the app (Finder/Launchpad/Spotlight) = show the host window.
        if let host {
            host.showWindow()
        } else if !flag, client == nil, !AppDelegate.isRunningUnitTests {
            showRolePicker()   // the role picker may never have been created (e.g. launched as host, then reopened by the system)
        }
        return true
    }
}
