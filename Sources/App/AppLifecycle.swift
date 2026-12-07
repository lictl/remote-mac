import AppKit
import ServiceManagement

/// 角色记忆、重启、登录时启动 —— 被控端"常驻服务"的生命周期支撑。
enum AppLifecycle {
    enum Role: String { case host, client }

    private static let roleKey = "remotemac.role"
    private static let guidePendingKey = "remotemac.permissionGuidePending"

    /// 记住的角色。只记被控端:它要开机自启、被系统「退出并重新打开」后直接回到服务状态。
    /// 控制端每次启动都可以重新选。
    static var savedRole: Role? {
        get { UserDefaults.standard.string(forKey: roleKey).flatMap(Role.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: roleKey) }
    }

    /// 权限引导进行中(用户为授权而重启了 app)。重启后若权限已齐,据此弹出被控端窗口作为"完成"反馈。
    static var permissionGuidePending: Bool {
        get { UserDefaults.standard.bool(forKey: guidePendingKey) }
        set { UserDefaults.standard.set(newValue, forKey: guidePendingKey) }
    }

    /// 退出并重新打开本 app。等当前进程真正退出后再 `open`,避免新实例被当成"已在运行"而只激活旧进程。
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
            NSLog("[RemoteMac] 重启失败: \(error)")
            return
        }
        NSApp.terminate(nil)
    }

    // MARK: - 登录时启动(SMAppService,macOS 13+)

    enum LoginItemState { case enabled, disabled, needsApproval }

    static var loginItemState: LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .needsApproval
        default: return .disabled
        }
    }

    /// 开/关登录时启动。需要用户在「系统设置 › 登录项」批准时,顺手打开该面板。返回是否成功提交。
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
            NSLog("[RemoteMac] 设置登录时启动失败: \(error)")
            return false
        }
    }
}
