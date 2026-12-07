import AppKit

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
// 被控端以菜单栏 app 常驻(无 Dock 图标);其余情况(角色选择/控制端)是普通 app。
app.setActivationPolicy(AppDelegate.launchRole == .host ? .accessory : .regular)
AppMenu.install(appName: "RemoteMac")
app.run()
