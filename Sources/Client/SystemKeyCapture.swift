import AppKit
import CoreGraphics
import ApplicationServices

/// System-level keyboard capture: a `CGEventTap` at the head of the session event stream intercepts
/// keyDown/keyUp/flagsChanged, so we also get shortcuts the system would consume first
/// (Cmd+Tab, Cmd+Space, etc.).
///
/// ## Why NSEvent alone isn't enough
/// `RemoteControlView`'s NSEvent overrides only see keyboard events "dispatched to this process";
/// global shortcuts like Cmd+Tab that WindowServer/Dock handle first never enter this process's
/// responder chain. A CGEventTap at `.cgSessionEventTap` / `.headInsertEventTap` (front of the
/// session stream) sees events **before** the system responds, and consumes them by returning nil
/// from the callback so the local Mac doesn't react.
///
/// ## Consistency with the host (important)
/// The forwarded `modifiers` is `event.flags.rawValue`, i.e. raw **CGEventFlags** bits. The host's
/// `EventInjector` injects `.key` with `e.flags = CGEventFlags(rawValue: modifiers)` directly, so
/// both ends match and modifiers are restored correctly on the host. The NSEvent path differs
/// (NSEvent.ModifierFlags uses different bits), which is why system capture uses CGEventFlags to
/// get end-to-end correct modifier bits.
///
/// ## Focus awareness
/// Whether to consume is decided by the injected `shouldCapture` (AppDelegate wires it to "window
/// is key and app is active"). `shouldCapture()` true: convert to `InputEvent.key`, pass to `onKey`
/// and `return nil` (swallow the local event); false: pass through so the local MacBook works as usual.
///
/// ## Lifetime / memory
/// `tapCreate`'s `userInfo` holds `Unmanaged.passUnretained(self)` (raw pointer, no retain), read
/// back with `takeUnretainedValue()` in the callback. So **this instance must outlive the tap**:
/// AppDelegate must hold it strongly (`private let keyCapture = SystemKeyCapture()`), or the
/// callback hits a dangling pointer. This instance owns tap/runLoopSource and tears them down in `stop()`.
final class SystemKeyCapture {
    /// Called when a keyboard event is intercepted while consuming (modifiers already in CGEventFlags bits).
    var onKey: ((InputEvent) -> Void)?
    /// Whether to consume local events (forwarding them to the host); false passes them through locally. Defaults to not consuming.
    var shouldCapture: () -> Bool = { false }

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    /// Checks/requests Accessibility permission, a hard requirement for a CGEventTap to intercept keys.
    /// With prompt: if not granted, shows the system dialog pointing to "System Settings > Privacy & Security > Accessibility".
    @discardableResult
    func ensureAccessibility() -> Bool {
        let opt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opt)
    }

    /// Creates and enables the tap on the current run loop. Must be called on the **main thread** (AppDelegate launch is on the main thread).
    func start() {
        let mask = (1 << CGEventType.keyDown.rawValue)
                 | (1 << CGEventType.keyUp.rawValue)
                 | (1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<SystemKeyCapture>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask), callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            NSLog("[RemoteMac] Failed to create CGEventTap (needs Accessibility permission)")
            return
        }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.runLoopSource = src
        NSLog("[RemoteMac] System keyboard capture started")
    }

    /// Tap callback body. First, if the tap was disabled (timeout/user input) → re-enable it;
    /// then `shouldCapture` decides whether to consume (return nil) or pass through (return as is).
    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard shouldCapture() else { return Unmanaged.passUnretained(event) }
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let modifiers = event.flags.rawValue
        let down: Bool
        if type == .flagsChanged {
            down = SystemKeyCapture.modifierDown(keyCode: keyCode, flags: event.flags)
        } else {
            down = (type == .keyDown)
        }
        onKey?(.key(keyCode: keyCode, down: down, modifiers: modifiers))
        return nil
    }

    /// Pressing/releasing a modifier alone yields only flagsChanged (no keyDown/Up): down/up is
    /// whether the CGEventFlags bit for that key code is currently set. Key codes are virtual key
    /// codes (one each for left and right modifiers).
    private static func modifierDown(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        switch keyCode {
        case 55, 54: return flags.contains(.maskCommand)
        case 56, 60: return flags.contains(.maskShift)
        case 58, 61: return flags.contains(.maskAlternate)
        case 59, 62: return flags.contains(.maskControl)
        case 57:     return flags.contains(.maskAlphaShift)
        case 63:     return flags.contains(.maskSecondaryFn)
        default:     return false
        }
    }

    /// Tears down the tap and run loop source.
    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, .commonModes) }
        tap = nil; runLoopSource = nil
    }
}
