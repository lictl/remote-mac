import AppKit
import ApplicationServices
import CoreGraphics

/// 被控端所需的系统权限:状态查询、申请、以及「系统设置」对应面板的直达链接。
///
/// - 屏幕录制(必需):共享画面。**授权后须重启 app 才生效**(ScreenCaptureKit 的授权状态按进程缓存)。
/// - 辅助功能(必需):注入鼠标/键盘。授权即时生效。
/// - 自动化 › 系统事件(可选):触控板手势切桌面/调度中心。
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

    /// 「系统设置 › 隐私与安全性」里对应面板。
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

    /// 当前状态(不弹任何系统对话框)。主线程调用。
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
            default: return .unknown   // 系统事件未运行等:判断不了
            }
        }
    }

    /// 申请权限并打开对应设置面板。系统只在**第一次**申请时弹对话框,之后只能去设置里手动打开,
    /// 所以总是顺手把面板打开。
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
            // 系统事件须在运行才能询问;询问会阻塞直到用户选择 → 放后台线程。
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

    /// 必需权限是否都已到位。
    static var requiredGranted: Bool {
        allCases.filter(\.isRequired).allSatisfy { $0.status == .granted }
    }

    private static func automationStatus(ask: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: systemEventsBundleID)
        guard let desc = target.aeDesc else { return OSStatus(procNotFound) }
        return AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, ask)
    }
}
