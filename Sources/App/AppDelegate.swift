import AppKit

/// 单 app 顶层委托:启动先弹**角色选择**(控制端 / 被控端),选后启动对应控制器。
/// 两端合一——一次安装、一套权限、一个 bundle。底层(加密/分帧/音频/协议)本就共用。
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var roleWindow: NSWindow!
    private var host: HostController?
    private var client: ClientController?
    /// 正在替换 app(自动更新):角色已停,别因「最后一个窗口关了」而退出,等 AppUpdater 自己结束进程。
    private var installingUpdate = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 角色来源:env(REMOTEMAC_ROLE=host/client)> 记住的被控端角色 > 角色选择窗。
        // 记住的被控端 = 常驻服务:开机自启、系统「退出并重新打开」后都静默回到菜单栏服务状态。
        // 单元测试以本 app 为宿主:不启动任何角色(否则记住的被控端会在跑测试时真的开服务、挂菜单栏)。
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

    /// 启动时应进入的角色(main.swift 也据此提前设好激活策略,避免被控端闪一下 Dock 图标)。
    static var launchRole: AppLifecycle.Role? {
        if isRunningUnitTests { return nil }
        switch ProcessInfo.processInfo.environment["REMOTEMAC_ROLE"] {
        case "host":   return .host
        case "client": return .client
        default:       return AppLifecycle.savedRole
        }
    }

    // MARK: - 角色选择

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
    /// 被控端:记住角色、以菜单栏 app 运行(无 Dock 图标)。
    private func startHost(showWindow: Bool) {
        roleWindow?.orderOut(nil)
        AppLifecycle.savedRole = .host
        NSApp.setActivationPolicy(.accessory)
        let hc = HostController(); host = hc
        hc.onSwitchRole = { [weak self] in self?.switchRole() }
        hc.start(showWindow: showWindow)
    }

    /// 从当前角色返回选择窗:停掉并释放当前角色,重新展示角色选择(控制器已先 orderOut 自己的窗口)。
    /// 离开被控端 = 不再常驻:忘掉角色、取消登录时启动(否则开机会冒出一个角色选择窗)。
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

    // MARK: - 自动更新

    /// 替换 app 前:停掉当前角色(断开会话、停止推流),收起角色选择窗。
    /// 被控端角色仍记着,新版本启动后会直接回到菜单栏服务状态。
    private func quiesceForUpdate() {
        installingUpdate = true
        host?.stop(); host = nil
        client?.stop(); client = nil
        roleWindow?.orderOut(nil)
    }

    /// 安装失败、旧 app 仍在运行:按启动时的规则重新进入角色。
    private func resumeAfterFailedUpdate() {
        installingUpdate = false
        startLaunchRole()
    }

    // MARK: - 生命周期(按所选角色分派)

    func applicationWillTerminate(_ notification: Notification) {
        host?.stop()
        client?.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 被控端常驻(关窗不退,仍在后台推流);控制端非常驻(关连接窗=退);未选角色时关掉即退。
        if installingUpdate { return false }
        if let host { return !host.staysResidentOnWindowClose }
        if let client { return !client.staysResidentOnWindowClose }
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 被控端在菜单栏常驻:再次打开 app(Finder/启动台/Spotlight)= 唤出被控端窗口。
        if let host {
            host.showWindow()
        } else if !flag, client == nil, !AppDelegate.isRunningUnitTests {
            showRolePicker()   // 角色选择窗可能从未建过(如以被控端启动后又被系统重开)
        }
        return true
    }
}
