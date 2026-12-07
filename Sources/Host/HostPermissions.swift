import AppKit
import ApplicationServices
import CoreGraphics

/// System permissions the host needs: status checks, requests, and direct links to the matching System Settings panes.
///
/// - Screen Recording (required): shares the screen. **Takes effect only after an app restart**
///   (ScreenCaptureKit caches the authorization per process).
/// - Accessibility (required): injects mouse/keyboard input. Takes effect immediately.
/// - Automation › System Events (optional): trackpad gestures to switch Spaces / Mission Control.
enum HostPermission: CaseIterable {
    case screenRecording
    case accessibility
    case automation

    enum Status { case granted, missing, unknown }

    var title: String {
        switch self {
        case .screenRecording: return String(localized: "Screen Recording")
        case .accessibility:   return String(localized: "Accessibility")
        case .automation:      return String(localized: "Automation › System Events")
        }
    }

    var detail: String {
        switch self {
        case .screenRecording: return String(localized: "Shares this Mac’s screen. Required; restart RemoteMac after granting.")
        case .accessibility:   return String(localized: "Lets the Controller’s mouse and keyboard act on this Mac. Required.")
        case .automation:      return String(localized: "Trackpad gestures for switching desktops / Mission Control. Optional.")
        }
    }

    var isRequired: Bool { self != .automation }

    /// The matching pane in System Settings › Privacy & Security.
    private var settingsURL: URL {
        let anchor: String
        switch self {
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .accessibility:   anchor = "Privacy_Accessibility"
        case .automation:      anchor = "Privacy_Automation"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }

    private static let systemEventsBundleID = "com.apple.systemevents"

    /// Current status (shows no system dialog). Call on the main thread.
    var status: Status {
        switch self {
        case .screenRecording:
            return CGPreflightScreenCaptureAccess() ? .granted : .missing
        case .accessibility:
            return AXIsProcessTrusted() ? .granted : .missing
        case .automation:
            switch Self.automationStatus(ask: false) {
            case noErr: return .granted
            case OSStatus(errAEEventNotPermitted): return .missing
            case OSStatus(errAEEventWouldRequireUserConsent): return .missing
            default: return .unknown   // e.g. System Events not running: can't tell
            }
        }
    }

    /// Requests the permission and opens its settings pane. The system only shows a dialog on the
    /// **first** request; after that it must be enabled manually in Settings, so always open the pane too.
    func request() {
        switch self {
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            NSWorkspace.shared.open(settingsURL)
        case .accessibility:
            let opt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opt)
            NSWorkspace.shared.open(settingsURL)
        case .automation:
            // System Events must be running before we can ask; asking blocks until the user chooses → background thread.
            let url = URL(fileURLWithPath: "/System/Library/CoreServices/System Events.app")
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
                DispatchQueue.global().async {
                    let result = Self.automationStatus(ask: true)
                    if result == OSStatus(errAEEventNotPermitted) {
                        DispatchQueue.main.async { NSWorkspace.shared.open(self.settingsURL) }
                    }
                }
            }
        }
    }

    func openSettings() { NSWorkspace.shared.open(settingsURL) }

    /// Whether all required permissions are granted.
    static var requiredGranted: Bool {
        allCases.filter(\.isRequired).allSatisfy { $0.status == .granted }
    }

    private static func automationStatus(ask: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: systemEventsBundleID)
        guard let desc = target.aeDesc else { return OSStatus(procNotFound) }
        return AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, ask)
    }
}
