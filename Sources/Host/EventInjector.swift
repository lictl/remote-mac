import CoreGraphics
import AppKit

/// Injects `InputEvent`s into the Studio (host) via `CGEventPost`.
///
/// Coordinate convention: the client normalizes the click point to 0..1 (relative to the video content
/// area, after letterbox correction), where ny=0 is the **top** of the content area and ny=1 the **bottom**
/// (see RemoteControlView). Here the normalized point is mapped back onto the main display's global rect
/// `CGDisplayBounds(CGMainDisplayID())`.
/// Key point: `CGDisplayBounds` uses global coordinates with a **top-left origin, y pointing down** (unlike
/// NSScreen's bottom-up space). So ny=0 (video top) → bounds.minY (screen top), and plain
/// `minY + ny*height` is correct with no flip here; the flip already happened on the client capture side.
/// CGEvent injection uses the same top-left global space, so "click at top of client video → top of Studio screen" holds.
final class EventInjector {
    /// Last mouse position (global pixels). Button, scroll and drag events all reuse it,
    /// since they carry no coordinates of their own and must land where the last mouseMove did.
    private var lastPoint = CGPoint.zero
    /// Whether the left button is down; decides if mouseMove posts `.mouseMoved` or `.leftMouseDragged`.
    private var leftDown = false
    /// Keys/mouse buttons injected but not yet released. `releaseAll()` releases them at session end so the host doesn't get stuck keys.
    private var held = HeldInputTracker()
    /// Fractional remainder of pixel scrolling (trackpad deltas are often fractions like 0.5px; the integer part is injected, the rest carries over).
    private var scrollRemainder = (x: 0.0, y: 0.0)
    /// Scroll sensitivity multiplier (Settings / `REMOTEMAC_SCROLL_SCALE`, default 1 = same feel as on the controller itself).
    /// Read per session so a change in Settings applies to the next connection.
    private var scrollScale = AppSettings.scrollScale

    /// Injects one event. Called only on HostServer's internal queue (same thread as `releaseAll`, so state needs no lock).
    func inject(_ event: InputEvent) {
        held.record(event)
        let b = CGDisplayBounds(CGMainDisplayID())
        switch event {
        case .mouseMove(let nx, let ny):
            // Float64 from the network may be NaN/Inf/out of range (the wire format allows any bit pattern): clamp to 0..1, drop non-finite,
            // otherwise CGPoint(NaN) corrupts WindowServer's cursor state.
            guard nx.isFinite, ny.isFinite else { return }
            let cx = min(max(nx, 0), 1), cy = min(max(ny, 0), 1)
            lastPoint = CGPoint(x: b.minX + CGFloat(cx) * b.width,
                                y: b.minY + CGFloat(cy) * b.height)
            let type: CGEventType = leftDown ? .leftMouseDragged : .mouseMoved
            post(CGEvent(mouseEventSource: nil, mouseType: type,
                         mouseCursorPosition: lastPoint, mouseButton: .left))

        case .mouseButton(let button, let down):
            let left = button == 0
            if left { leftDown = down }
            let type: CGEventType = left ? (down ? .leftMouseDown : .leftMouseUp)
                                         : (down ? .rightMouseDown : .rightMouseUp)
            post(CGEvent(mouseEventSource: nil, mouseType: type,
                         mouseCursorPosition: lastPoint,
                         mouseButton: left ? .left : .right))

        case .scroll(let dx, let dy, let precise, let phase, let momentum):
            // Must clamp first: `Int32(_: Double)` traps on NaN/Inf/out-of-Int32-range values.
            // This is a network payload; bad values must not crash the host. ±10000 per event is far beyond real scrolling.
            guard dx.isFinite, dy.isFinite else { return }
            let sx = min(max(dx * scrollScale, -10_000), 10_000)
            let sy = min(max(dy * scrollScale, -10_000), 10_000)
            postScroll(dx: sx, dy: sy, precise: precise, phase: phase, momentum: momentum)

        case .key(let keyCode, let down, let modifiers):
            let e = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: down)
            e?.flags = CGEventFlags(rawValue: modifiers)
            post(e)

        case .switchSpace(let left):
            switchSpace(left: left)

        case .missionControl(let up):
            missionControl(up: up)
        }
    }

    /// Injects a scroll.
    ///
    /// Trackpad (precise): the controller's deltas **have already gone through its own acceleration curve**. Injected as plain
    /// scroll-wheel events, the host would treat them as "wheel clicks" and accelerate again → a two-finger swipe flies off.
    /// So mark them as **continuous** scrolling (`IsContinuous=1`) with gesture/momentum phases; the host then uses them as-is
    /// with trackpad semantics (including apps' bounce and momentum handling), with no second acceleration.
    /// Fractional pixels accumulate so slow scrolling isn't lost.
    /// Mouse wheel (not precise): deltas are in "lines", injected as lines (they used to be sent as pixels, so the wheel barely moved).
    private func postScroll(dx: Double, dy: Double, precise: Bool, phase: UInt8, momentum: UInt8) {
        guard precise else {
            let lx = Int32(dx.rounded(.awayFromZero)), ly = Int32(dy.rounded(.awayFromZero))
            post(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: ly, wheel2: lx, wheel3: 0))
            return
        }
        if phase == 1 || phase == 128 || (momentum == 1) { scrollRemainder = (0, 0) }   // new gesture: clear remainder
        let totalX = dx + scrollRemainder.x, totalY = dy + scrollRemainder.y
        let ix = totalX.rounded(.towardZero), iy = totalY.rounded(.towardZero)
        scrollRemainder = (totalX - ix, totalY - iy)
        guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                              wheel1: Int32(iy), wheel2: Int32(ix), wheel3: 0) else { return }
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
        e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum))
        // Don't touch FixedPtDelta by hand: it's in "lines" and the initializer already converted from pixels; setting pixels there makes line-scrolling apps scroll 10x too far.
        post(e)
    }

    /// Session end (disconnect / replaced / controller offline): release every key and mouse button still held.
    /// With the link gone the controller's keyUp never arrives; without this ⌘/⇧ would stay pressed on the host.
    func releaseAll() {
        let releases = held.releaseAll()
        if !releases.isEmpty { NSLog("[RemoteMac] Session ended, releasing %d held keys/mouse buttons", releases.count) }
        releases.forEach(inject)
        scrollScale = AppSettings.scrollScale   // pick up a change made in Settings for the next session
    }

    /// Switches Spaces on the host.
    ///
    /// ## Why AppleScript instead of CGEvent arrow keys
    /// Modern macOS (especially Sonoma/Tahoe) **silently swallows** system hotkeys built from synthesized arrow/function keys.
    /// A direct `CGEvent(... virtualKey: 123/124 ...)` + Ctrl on the host won't trigger "Move left/right a space",
    /// and may instead leak escape sequences like `[;5D` to the frontmost app. Going through `System Events` (a trusted process)
    /// to send `key code N using control down` gets the hotkey recognized.
    ///
    /// ## Prerequisites (user must enable)
    /// On the host, "System Settings › Keyboard › Keyboard Shortcuts › Mission Control › Move left/right a space" **must be enabled**,
    /// otherwise key code 123/124 + Ctrl maps to no shortcut and nothing switches.
    /// The first osascript run from the Host process triggers an **Automation permission** prompt (allow controlling System Events);
    /// it only works after the user clicks Allow.
    ///
    /// ## Non-blocking
    /// After `try? p.run()` we do **not** `waitUntilExit()`: the injection path must not stall on osascript startup (tens of ms).
    /// The system reaps the process on exit; construction/launch failures are silently dropped, never a crash.
    private func switchSpace(left: Bool) {
        // 123 = left arrow (move left a space), 124 = right arrow (move right a space).
        let keyCode = left ? 123 : 124
        let script = "tell application \"System Events\" to key code \(keyCode) using control down"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        try? p.run()   // non-blocking: no waitUntilExit, so the injection path isn't blocked
    }

    /// Opens Mission Control / App Exposé on the host (vertical gesture).
    ///
    /// Same reason as `switchSpace`: modern macOS silently swallows synthesized function-key system hotkeys, so go through
    /// `System Events` to send `key code 126/125 using control down`.
    /// - up=true: key code 126 (↑) + Ctrl = Mission Control.
    /// - up=false: key code 125 (↓) + Ctrl = Application windows (App Exposé).
    ///
    /// ## Prerequisites (user must enable)
    /// On the host, "Mission Control" and "Application windows" under "System Settings › Keyboard › Keyboard Shortcuts › Mission Control"
    /// **must be enabled** (same panel as the Ctrl+←/→ Space switching). Non-blocking; failures are silently dropped.
    private func missionControl(up: Bool) {
        let keyCode = up ? 126 : 125
        let script = "tell application \"System Events\" to key code \(keyCode) using control down"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        try? p.run()   // non-blocking: no waitUntilExit
    }

    /// Single posting point. CGEvent initializers can return nil (e.g. resource exhaustion); failures are silently dropped, never a crash.
    /// `.cgSessionEventTap` injects into the user session's event stream so global clicks/typing take effect.
    private func post(_ event: CGEvent?) {
        event?.post(tap: .cgSessionEventTap)
    }

    /// Checks/requests Accessibility permission, a hard prerequisite for CGEventPost injection.
    /// With the prompt option: if not granted, shows the system dialog pointing the user to "System Settings > Privacy & Security > Accessibility".
    @discardableResult
    func ensureAccessibility() -> Bool {
        let opt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opt)
    }
}
