import AppKit

/// Host menu bar icon and menu. The host lives in the menu bar (no Dock icon), so this is its main entry point.
///
/// The menu is rebuilt from `state()` each time it opens (connection, remote code, permissions
/// and login item all change at any time); actions are handed back to HostController via closures.
final class HostStatusBar: NSObject, NSMenuDelegate {
    struct State {
        var serving: Bool
        var connected: Bool
        /// WAN remote code; nil on the LAN.
        var roomCode: String?
        /// The pairing passphrase can be copied (it is in the keychain, not from the config file).
        var canCopySecret: Bool
        var permissionsReady: Bool
        var launchAtLogin: AppLifecycle.LoginItemState
        /// Temporary warning (e.g. "remote code already in use"), shown at the top of the menu if set.
        var notice: String?
    }

    struct Actions {
        var copyRoomCode: () -> Void
        var copySecret: () -> Void
        var toggleServing: () -> Void
        var refreshRoomCode: () -> Void
        var regenerateSecret: () -> Void
        var showPermissions: () -> Void
        var toggleLaunchAtLogin: () -> Void
        var showWindow: () -> Void
        var showSettings: () -> Void
        var switchRole: () -> Void
        var checkForUpdates: () -> Void
        var quit: () -> Void
    }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private(set) var menu = NSMenu()
    private let state: () -> State
    private let actions: Actions

    init(state: @escaping () -> State, actions: Actions) {
        self.state = state
        self.actions = actions
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        refreshIcon()
    }

    func remove() {
        NSStatusBar.system.removeStatusItem(item)
    }

    /// Updates the icon and tooltip from the current state (HostController calls this on state changes).
    func refreshIcon() {
        let s = state()
        let symbol: String
        let tip: String
        if !s.permissionsReady {
            symbol = "display.trianglebadge.exclamationmark"; tip = String(localized: "RemoteMac · Host permissions incomplete")
        } else if !s.serving {
            symbol = "pause.rectangle"; tip = String(localized: "RemoteMac · Remote control paused")
        } else if s.connected {
            symbol = "rectangle.inset.filled.and.person.filled"; tip = String(localized: "RemoteMac · Controller connected")
        } else {
            symbol = "display"; tip = String(localized: "RemoteMac · Waiting for a connection")
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            ?? NSImage(systemSymbolName: "display", accessibilityDescription: tip)
        image?.isTemplate = true
        item.button?.image = image
        item.button?.toolTip = tip
    }

    // MARK: - Menu

    /// There is only one menu (`self.menu`); the parameter is that same menu, so we work on `self.menu`.
    func menuNeedsUpdate(_: NSMenu) {
        let s = state()
        menu.removeAllItems()

        if let notice = s.notice { addInfo(notice) }
        if !s.permissionsReady {
            add(String(localized: "⚠️ Permissions incomplete — click to set up…"), actions.showPermissions)
            menu.addItem(.separator())
        }

        let status: String
        if !s.serving { status = String(localized: "⊘ Remote control paused") }
        else if s.connected { status = String(localized: "● Controller connected") }
        else { status = String(localized: "○ Waiting for a Controller") }
        addInfo(status)

        if let code = s.roomCode {
            add(String(localized: "Room code  \(code)"), actions.copyRoomCode, tip: String(localized: "Click to copy"))
        } else {
            addInfo(String(localized: "Local network · \(HostIdentity.displayName)"))
        }
        if s.canCopySecret { add(String(localized: "Copy pairing secret"), actions.copySecret) }

        menu.addItem(.separator())
        add(String(localized: "Allow remote control"), actions.toggleServing, checked: s.serving)
        if s.roomCode != nil { add(String(localized: "Refresh room code"), actions.refreshRoomCode) }
        if s.canCopySecret { add(String(localized: "Regenerate pairing secret…"), actions.regenerateSecret) }

        menu.addItem(.separator())
        add(String(localized: "Permissions…"), actions.showPermissions)
        let login = add(s.launchAtLogin == .needsApproval ? String(localized: "Launch at login (needs approval in System Settings)") : String(localized: "Launch at login"),
                        actions.toggleLaunchAtLogin, checked: s.launchAtLogin != .disabled)
        login.state = s.launchAtLogin == .enabled ? .on : (s.launchAtLogin == .needsApproval ? .mixed : .off)
        add(String(localized: "Show Host window"), actions.showWindow)
        add(String(localized: "Settings…"), actions.showSettings, key: ",")
        add(String(localized: "Check for Updates…"), actions.checkForUpdates)

        menu.addItem(.separator())
        add(String(localized: "Switch to Controller…"), actions.switchRole)
        add(String(localized: "Quit RemoteMac"), actions.quit, key: "q")
    }

    private func addInfo(_ title: String) {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        menu.addItem(i)
    }

    @discardableResult
    private func add(_ title: String, _ action: @escaping () -> Void,
                     checked: Bool? = nil, tip: String? = nil, key: String = "") -> NSMenuItem {
        let i = ClosureMenuItem(title: title, keyEquivalent: key, handler: action)
        if let checked { i.state = checked ? .on : .off }
        i.toolTip = tip
        menu.addItem(i)
        return i
    }
}

/// Menu item whose action is a closure (saves writing an @objc selector per item).
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: keyEquivalent)
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) unsupported") }

    @objc private func fire() { handler() }
}
