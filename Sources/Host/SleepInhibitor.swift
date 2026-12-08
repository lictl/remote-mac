import Foundation

/// Prevents idle system/display sleep. A remotely controlled host must stay awake:
/// if the Studio has gone to system sleep when someone away from home wants to connect, there is
/// no host on the relay at all and the connection fails; and display sleep makes ScreenCaptureKit
/// stop delivering frames (the compositor stops drawing) → frozen picture.
///
/// Built on `ProcessInfo.beginActivity`, an IOKit power assertion owned by this process; active
/// while the token is held. `end()` or releasing the token restores the normal power policy, and
/// macOS drops the assertion itself when the process exits or crashes, so unlike a `caffeinate`
/// child process nothing can outlive the app.
/// Note: this only blocks **idle** sleep; closing the lid or choosing "Sleep" still sleeps
/// (intended: we don't override the user's explicit intent).
final class SleepInhibitor {
    private var token: NSObjectProtocol?

    /// Starts blocking idle sleep (idempotent: no second request if already held).
    func begin(reason: String) {
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled],
            reason: reason)
        NSLog("[RemoteMac] Idle sleep blocked (resident remote control): %@", reason)
    }

    /// Restores the normal power policy.
    func end() {
        if let token {
            ProcessInfo.processInfo.endActivity(token)
            NSLog("[RemoteMac] Power policy restored (sleep no longer blocked)")
        }
        token = nil
    }
}
