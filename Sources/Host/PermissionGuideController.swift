import AppKit

/// Host permission guide window: shows each permission's status, a "Grant..." button that opens
/// System Settings directly, and "Restart RemoteMac" at the bottom.
///
/// Screen Recording only takes effect after the process restarts. Either restart path comes back here:
///   - clicking "Restart RemoteMac" in this window;
///   - macOS's own "Quit & Reopen" prompt after toggling it on in System Settings.
/// The role is remembered (`AppLifecycle.savedRole`), so after a restart we launch straight into
/// the host; permissions still missing → the guide shows again, all granted → the host window opens.
final class PermissionGuideController: NSObject, NSWindowDelegate {
    /// Called when the user clicks "Done" (required permissions granted); the argument says whether to enable launch at login.
    var onDone: ((_ launchAtLogin: Bool) -> Void)?

    private var window: NSWindow!
    private var rows: [(permission: HostPermission, icon: NSTextField, button: NSButton)] = []
    private var footnote: NSTextField!
    private var loginCheckbox: NSButton!
    private var doneButton: NSButton!
    private var relaunchButton: NSButton!
    private var pollTimer: Timer?
    /// "Grant..." was clicked for Screen Recording in this process: the system status only changes after a restart, so prompt the user to restart.
    private var requestedScreenRecording = false

    var isVisible: Bool { window?.isVisible ?? false }

    func show() {
        if window == nil { build() }
        refresh()
        AppLifecycle.permissionGuidePending = true
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startPolling()
    }

    func close() {
        pollTimer?.invalidate(); pollTimer = nil
        window?.orderOut(nil)
    }

    // MARK: - Build

    private func build() {
        let w: CGFloat = 480, h: CGFloat = 420, pad: CGFloat = 24
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "RemoteMac — Host Permissions")
        window.isReleasedWhenClosed = false
        window.delegate = self
        guard let content = window.contentView else { return }

        let title = NSTextField(labelWithString: String(localized: "Let this Mac be controlled remotely"))
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.frame = NSRect(x: pad, y: h - 48, width: w - pad * 2, height: 22)
        content.addSubview(title)

        let intro = NSTextField(wrappingLabelWithString:
            String(localized: "RemoteMac needs these permissions. Click “Grant…” to open each System Settings pane and turn RemoteMac on."))
        intro.font = .systemFont(ofSize: 12)
        intro.textColor = .secondaryLabelColor
        intro.frame = NSRect(x: pad, y: h - 88, width: w - pad * 2, height: 34)
        content.addSubview(intro)

        var y = h - 104
        for permission in HostPermission.allCases {
            y -= 62
            let icon = NSTextField(labelWithString: "")
            icon.font = .systemFont(ofSize: 20)
            icon.alignment = .center
            icon.frame = NSRect(x: pad, y: y + 20, width: 26, height: 26)
            content.addSubview(icon)

            let name = NSTextField(labelWithString: permission.title + (permission.isRequired ? "" : String(localized: " (optional)")))
            name.font = .systemFont(ofSize: 13, weight: .semibold)
            name.frame = NSRect(x: pad + 36, y: y + 30, width: 280, height: 18)
            content.addSubview(name)

            let detail = NSTextField(wrappingLabelWithString: permission.detail)
            detail.font = .systemFont(ofSize: 11)
            detail.textColor = .secondaryLabelColor
            detail.frame = NSRect(x: pad + 36, y: y, width: 300, height: 30)
            content.addSubview(detail)

            let button = NSButton(title: String(localized: "Grant…"), target: self, action: #selector(grantTapped(_:)))
            button.bezelStyle = .rounded
            button.tag = HostPermission.allCases.firstIndex(of: permission)!
            button.frame = NSRect(x: w - pad - 96, y: y + 18, width: 96, height: 28)
            content.addSubview(button)
            rows.append((permission, icon, button))
        }

        footnote = NSTextField(wrappingLabelWithString: "")
        footnote.font = .systemFont(ofSize: 11)
        footnote.textColor = .systemOrange
        footnote.frame = NSRect(x: pad, y: 84, width: w - pad * 2, height: 30)
        content.addSubview(footnote)

        loginCheckbox = NSButton(checkboxWithTitle: String(localized: "Start the Host at login (stays in the menu bar)"), target: nil, action: nil)
        loginCheckbox.state = .on   // on by default: the point of a host is being reachable when nobody is at it
        loginCheckbox.frame = NSRect(x: pad, y: 58, width: w - pad * 2, height: 20)
        content.addSubview(loginCheckbox)

        relaunchButton = NSButton(title: String(localized: "Restart RemoteMac"), target: self, action: #selector(relaunchTapped))
        relaunchButton.bezelStyle = .rounded
        relaunchButton.frame = NSRect(x: pad - 6, y: 14, width: 160, height: 32)
        content.addSubview(relaunchButton)

        let later = NSButton(title: String(localized: "Later"), target: self, action: #selector(laterTapped))
        later.bezelStyle = .rounded
        later.frame = NSRect(x: w - pad - 200 + 6, y: 14, width: 92, height: 32)
        content.addSubview(later)

        doneButton = NSButton(title: String(localized: "Done"), target: self, action: #selector(doneTapped))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        doneButton.frame = NSRect(x: w - pad - 100 + 6, y: 14, width: 100, height: 32)
        content.addSubview(doneButton)
    }

    // MARK: - Status

    private func startPolling() {
        pollTimer?.invalidate()
        // Granting happens in System Settings and the app gets no notification → check every second while the window is shown.
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    private func refresh() {
        for row in rows {
            switch row.permission.status {
            case .granted:
                row.icon.stringValue = "✅"
                row.button.title = String(localized: "Granted")
                row.button.isEnabled = false
            case .missing, .unknown:
                row.icon.stringValue = row.permission.isRequired ? "⚠️" : "○"
                row.button.title = String(localized: "Grant…")
                row.button.isEnabled = true
            }
        }
        let ready = HostPermission.requiredGranted
        doneButton.isEnabled = ready
        if ready {
            footnote.stringValue = ""
        } else if requestedScreenRecording && HostPermission.screenRecording.status != .granted {
            footnote.stringValue = String(localized: "Turned on Screen Recording in System Settings? Click “Restart RemoteMac” for it to take effect (or choose “Quit & Reopen” in the system prompt).")
        } else {
            footnote.stringValue = String(localized: "Without the required permissions, a Controller can connect but won’t see the screen or be able to control it.")
        }
    }

    // MARK: - Actions

    @objc private func grantTapped(_ sender: NSButton) {
        let permission = HostPermission.allCases[sender.tag]
        if permission == .screenRecording { requestedScreenRecording = true }
        permission.request()
        refresh()
    }

    @objc private func relaunchTapped() {
        AppLifecycle.relaunch()
    }

    @objc private func laterTapped() {
        AppLifecycle.permissionGuidePending = false
        close()
    }

    @objc private func doneTapped() {
        AppLifecycle.permissionGuidePending = false
        close()
        onDone?(loginCheckbox.state == .on)
    }

    func windowWillClose(_ notification: Notification) {
        pollTimer?.invalidate(); pollTimer = nil
        AppLifecycle.permissionGuidePending = false
    }
}
