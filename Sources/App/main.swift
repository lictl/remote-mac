import AppKit

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
// The host stays resident as a menu bar app (no Dock icon); otherwise (role picker/client) it's a regular app.
app.setActivationPolicy(AppDelegate.launchRole == .host ? .accessory : .regular)
AppMenu.install(appName: "RemoteMac")
app.run()
