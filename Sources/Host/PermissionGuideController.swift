import AppKit

/// 被控端权限引导窗:逐项显示状态 + 「去授权」直达系统设置,底部「重新启动RemoteMac」。
///
/// 屏幕录制授权后必须重启进程才生效。重启有两条路,都能回到这里继续:
///   - 点本窗口的「重新启动RemoteMac」;
///   - 系统设置里勾选后,macOS 自己弹的「退出并重新打开」。
/// 角色已记住(`AppLifecycle.savedRole`),重启后直接以被控端启动;权限仍缺 → 引导窗再次出现,齐了 → 弹出被控端窗口。
final class PermissionGuideController: NSObject, NSWindowDelegate {
    /// 用户点「完成」(必需权限已齐)时回调;参数为是否开启登录时启动。
    var onDone: ((_ launchAtLogin: Bool) -> Void)?

    private var window: NSWindow!
    private var rows: [(permission: HostPermission, icon: NSTextField, button: NSButton)] = []
    private var footnote: NSTextField!
    private var loginCheckbox: NSButton!
    private var doneButton: NSButton!
    private var relaunchButton: NSButton!
    private var pollTimer: Timer?
    /// 本次进程内点过「去授权」的屏幕录制:系统状态要重启后才变,提示用户重启。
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

    // MARK: - 构建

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
        loginCheckbox.state = .on   // 推荐默认开:被控端的意义就是人不在跟前时也能连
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

    // MARK: - 状态

    private func startPolling() {
        pollTimer?.invalidate()
        // 授权在系统设置里完成,app 收不到通知 → 每秒查一次(窗口显示期间)。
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

    // MARK: - 动作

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
