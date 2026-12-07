import AppKit

/// 最小主菜单 —— 两个 app 之前都没设 `NSApp.mainMenu`,导致 Cmd+Q 等标准快捷键无处可投、不生效。
/// 提供「应用名 ▸ 隐藏/退出」+「窗口 ▸ 最小化/缩放」,让鼠标点退出与 Cmd+Q(未被键盘捕获消费时)可用。
///
/// 注意:Client 远程聚焦时,`SystemKeyCapture` 会在会话流最前消费 Cmd+Q 并转发给被控机,
/// 故此时 Cmd+Q 不会退出本机 Client —— 用菜单鼠标点「退出」即可(或先切走焦点再 Cmd+Q)。
/// Host 不捕获键盘,Cmd+Q 正常退出。
enum AppMenu {
    static func install(appName: String) {
        let mainMenu = NSMenu()

        // 应用菜单(第一项,标题由系统替换为应用名)。
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        let update = appMenu.addItem(withTitle: String(localized: "Check for Updates…"),
                                     action: #selector(UpdateController.checkForUpdates(_:)), keyEquivalent: "")
        update.target = MainActor.assumeIsolated { UpdateController.shared }   // 由 main.swift 在主线程调用
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: String(localized: "Hide \(appName)"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: String(localized: "Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: String(localized: "Quit \(appName)"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // 编辑菜单 —— 没有它,文本框里的 ⌘C/⌘V/⌘X/⌘A 无处投递(标准编辑快捷键靠 Edit 菜单项的
        // key equivalent 路由到第一响应者=字段编辑器)。这正是"输入远控码粘贴不上"的根因。
        // action=nil(默认)→ 走响应者链 → 聚焦的 NSTextField 字段编辑器响应 cut:/copy:/paste:/selectAll:。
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

        // 窗口菜单(最小化/缩放/前置)。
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
