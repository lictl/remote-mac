import AppKit
import AppUpdater

/// 自动更新:从本仓库的 GitHub Releases 检查新版(mxcl/AppUpdater)。
///
/// 发布约定(见 scripts/release.sh):每个 release 带一个 `remote-mac-<版本>.dmg`,DMG 顶层只有 `RemoteMac.app`。
/// AppUpdater 只装与当前 app **同一 Developer ID 团队、同一签名标识与 bundle ID** 的候选包,
/// 所以 ad-hoc 签名的开发构建可以检查,但装不上。
///
/// 时机:启动后与之后每小时各看一次「距上次检查是否已满 24 小时」,满了就静默检查(仅 Release 构建);
/// 菜单「检查更新…」随时手动检查。发现新版先问用户,确认后才下载、替换并重启。
@MainActor
final class UpdateController: NSObject {
    static let shared = UpdateController()

    /// 替换 app 前由 AppDelegate 停掉当前角色、并在安装期间禁止「关掉最后一个窗口就退出」。
    var quiesce: () -> Void = {}
    /// 安装失败时恢复(旧 app 仍在运行):重新进入启动时的角色。
    var resume: () -> Void = {}

    private let updater = AppUpdater(owner: "lictl", repo: "remote-mac")
    private var busy = false
    private var timer: Timer?

    private static let lastCheckKey = "remotemac.update.lastCheck"
    private static let skippedVersionKey = "remotemac.update.skippedVersion"
    private static let checkInterval: TimeInterval = 24 * 60 * 60

    private var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    /// 开始定期后台检查。开发构建不自动检查(签名对不上,装不了)。
    func startAutomaticChecks() {
        #if !DEBUG
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkIfDue() }
        let t = Timer(timeInterval: 60 * 60, repeats: true) { _ in
            MainActor.assumeIsolated { UpdateController.shared.checkIfDue() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        #endif
    }

    /// 菜单项「检查更新…」(应用菜单、被控端菜单栏菜单共用)。
    @objc func checkForUpdates(_ sender: Any?) {
        check(userInitiated: true)
    }

    private func checkIfDue() {
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        if Date().timeIntervalSince(last) >= Self.checkInterval { check(userInitiated: false) }
    }

    private func check(userInitiated: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            let update: Update?
            do {
                update = try await updater.check()
                UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
            } catch {
                NSLog("[RemoteMac] update check failed: \(error)")
                if userInitiated { showError(String(localized: "Couldn’t check for updates"), error) }
                return
            }
            guard let update else {
                if userInitiated { showUpToDate() }
                return
            }
            // 自动检查时尊重「跳过此版本」;手动检查总是提示。
            if !userInitiated, UserDefaults.standard.string(forKey: Self.skippedVersionKey) == update.version {
                await update.discard()
                return
            }
            await offer(update)
        }
    }

    private func offer(_ update: Update) async {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "RemoteMac \(update.version) is available")
        alert.informativeText = String(localized: "You have \(currentVersion). RemoteMac will download the update, then quit and reopen. A Host stops sharing this screen until it reopens.")
        alert.addButton(withTitle: String(localized: "Install and Relaunch"))
        alert.addButton(withTitle: String(localized: "Later"))
        alert.addButton(withTitle: String(localized: "Skip This Version"))
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            await install(update)
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(update.version, forKey: Self.skippedVersionKey)
            await update.discard()
        default:
            await update.discard()
        }
    }

    private func install(_ update: Update) async {
        let prepared: PreparedUpdate
        do {
            // 下载并校验(签名、团队、bundle ID);期间 app 照常运行。
            prepared = try await update.prepareInstallation()
        } catch {
            NSLog("[RemoteMac] update download failed: \(error)")
            showError(String(localized: "Couldn’t download the update"), error)
            return
        }
        quiesce()
        do {
            // 成功时 AppUpdater 自己 terminate 旧实例并启动新版本。
            try await prepared.installAndRelaunch()
        } catch {
            NSLog("[RemoteMac] update install failed: \(error)")
            resume()
            showError(String(localized: "Couldn’t install the update"), error)
        }
    }

    private func showUpToDate() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "RemoteMac is up to date")
        alert.informativeText = String(localized: "Version \(currentVersion) is the newest version.")
        alert.runModal()
    }

    private func showError(_ title: String, _ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }
}
