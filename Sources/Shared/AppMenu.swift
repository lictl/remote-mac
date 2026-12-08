import AppKit

/// Minimal main menu. Neither app used to set `NSApp.mainMenu`, so standard shortcuts like Cmd+Q
/// had nowhere to go and did nothing. Provides "App name ▸ Hide/Quit" + "Window ▸ Minimize/Zoom",
/// so quitting by mouse and Cmd+Q (when not consumed by keyboard capture) both work.
///
/// Note: while the client has remote focus, `SystemKeyCapture` consumes Cmd+Q at the head of the
/// session event stream and forwards it to the host, so Cmd+Q won't quit the local client then.
/// Click "Quit" in the menu instead (or move focus away first, then Cmd+Q).
/// The host doesn't capture the keyboard, so Cmd+Q quits normally.
enum AppMenu {
    static func install(appName: String) {
        let mainMenu = NSMenu()

        // App menu (first item; the system replaces its title with the app name).
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        let update = appMenu.addItem(withTitle: String(localized: "Check for Updates…"),
                                     action: #selector(UpdateController.checkForUpdates(_:)), keyEquivalent: "")
        update.target = MainActor.assumeIsolated { UpdateController.shared }   // called by main.swift on the main thread
        appMenu.addItem(NSMenuItem.separator())
        let settings = appMenu.addItem(withTitle: String(localized: "Settings…"),
                                       action: #selector(SettingsWindowController.show(_:)), keyEquivalent: ",")
        settings.target = SettingsWindowController.shared
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: String(localized: "Hide \(appName)"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: String(localized: "Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: String(localized: "Quit \(appName)"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // Edit menu. Without it, ⌘C/⌘V/⌘X/⌘A in text fields go nowhere (standard editing shortcuts
        // are routed to the first responder, i.e. the field editor, via the Edit menu items' key
        // equivalents). This was the root cause of "can't paste the remote code".
        // Targets are nil (default) → responder chain → the focused NSTextField's field editor handles cut:/copy:/paste:/selectAll:.
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: String(localized: "Edit"))
        editMenu.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        // Window menu (minimize/zoom/bring to front).
        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: String(localized: "Window"))
        windowMenu.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: String(localized: "Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }
}
