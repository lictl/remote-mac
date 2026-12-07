import AppKit
import AppUpdater

/// Automatic updates: checks this repository's GitHub Releases for a newer version (mxcl/AppUpdater).
///
/// Release convention (see scripts/release.sh): every release carries a `remote-mac-<version>.dmg`
/// whose top level contains only `RemoteMac.app`.
/// AppUpdater only installs a candidate with the **same Developer ID team, signing identity and
/// bundle ID** as the running app,
/// so ad-hoc-signed development builds can check for updates but can't install them.
///
/// When: at launch and then hourly, it checks whether 24 hours have passed since the last check and,
/// if so, checks silently (Release builds only);
/// the “Check for Updates…” menu item checks on demand. A new version is offered to the user first;
/// it's downloaded, installed and relaunched only after they confirm.
@MainActor
final class UpdateController: NSObject {
    static let shared = UpdateController()

    /// Called before the app is replaced: AppDelegate stops the current role and, while installing,
    /// disables quitting when the last window closes.
    var quiesce: () -> Void = {}
    /// Called when installing failed (the old app is still running): re-enter the launch role.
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

    /// Starts periodic background checks. Development builds don't check automatically (their
    /// signature doesn't match, so they couldn't install anything).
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

    /// The “Check for Updates…” menu item (shared by the app menu and the Host's menu bar menu).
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
            // Automatic checks respect “Skip This Version”; manual checks always prompt.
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
            // Download and verify (signature, team, bundle ID); the app keeps running meanwhile.
            prepared = try await update.prepareInstallation()
        } catch {
            NSLog("[RemoteMac] update download failed: \(error)")
            showError(String(localized: "Couldn’t download the update"), error)
            return
        }
        quiesce()
        do {
            // On success AppUpdater terminates the old instance and launches the new version itself.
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
