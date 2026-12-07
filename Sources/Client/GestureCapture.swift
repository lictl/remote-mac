import AppKit
import CoreGraphics
import ApplicationServices

/// Trackpad "switch Spaces" gesture capture: a `CGEventTap` intercepts the private dock-swipe
/// gesture events, turns a three/four-finger horizontal swipe into one discrete
/// `InputEvent.switchSpace(left:)` sent to the host, and **consumes it locally** (`return nil`)
/// so the local Space does not change.
///
/// Mirrors `SystemKeyCapture`: the tap sits on `.cgSessionEventTap`, refcon is
/// `Unmanaged.passUnretained(self)`, focus awareness is injected via `shouldCapture`, and
/// `.tapDisabledBy*` re-enables immediately. **This instance must outlive the tap**
/// (AppDelegate holds it strongly).
///
/// ## Field semantics (measured on real hardware with the GestureProbe v2 probe)
/// A dock-swipe is `type=30` (kCGSEventDockControl), `hidType(110)==23` (kIOHIDEventTypeDockSwipe).
/// - `axis(123)`: measured **horizontal Space switch == 1** (2/3 are vertical/other; passed
///   through to local Mission Control).
/// - `phase(132)`: 1=began 2=changed 4=ended 8=cancelled (**both 4 and 8 can end a gesture**).
/// - `progress(124)`: **floating point**, moves from 0 toward ±1 along the gesture's main axis.
///   **The sign is the direction.**
///   Important: read it with `getDoubleValueField`. `getIntegerValueField` truncates |x|<1 to 0,
///   which was the root cause of the old "swiping does nothing" bug (direction was always 0, so
///   emit was skipped by `value != 0`).
///
/// ## Trigger strategy
/// Don't wait for ended(4): as soon as this gesture's `|progress|` crosses the threshold, **send one**
/// switchSpace immediately (low latency, follows the finger, and sidesteps the 4-vs-8 end-phase
/// ambiguity), then never again within the same gesture (`firedThisGesture`).
/// While focused, consume all horizontal dock-swipes (and the accompanying type=29) so the local
/// Mac doesn't switch.
final class GestureCapture {
    /// Fired once per horizontal switch-Spaces gesture; `left` = switch to the left. The callback must only do a non-blocking `conn.send`.
    var onSwitchSpace: ((Bool) -> Void)?
    /// Fired once per **vertical** gesture; `up` = swipe up (up → Mission Control, down → App Exposé). The callback must only do a non-blocking `conn.send`.
    var onVerticalGesture: ((Bool) -> Void)?
    /// Whether to consume local gestures and forward them (when the remote window is focused). If false, pass them through so local Space switching / Mission Control work as usual.
    var shouldCapture: () -> Bool = { false }

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    // MARK: - In-flight gesture state (single-threaded: the tap callback runs on the main run loop)

    /// Whether this gesture has already sent a switchSpace (prevents one swipe from sending twice).
    private var firedThisGesture = false
    /// When a switch was last actually sent (systemUptime, monotonic), used for cooldown dedup.
    /// Absorbs the extra Space switch caused by the system splitting one physical swipe into two gestures.
    private var lastFireTime: TimeInterval = 0

    // MARK: - Private constants (all measured on real hardware with GestureProbe v2)

    // Important: never subscribe to type=29 (kCGSEventGesture). The trackpad fires it at ~120/s whenever
    // it moves, and with .defaultTap each one is a synchronous round trip through the main run loop. That
    // starves conn.send on the same thread (mouse commands to Studio) and video enqueue, so remote control
    // with a trackpad stutters. (Root cause cross-checked by 4 agents.) Switching Spaces only needs
    // type=30, and local suppression only needs to consume type=30; type=29 is useless.
    private static let typeDockControl: UInt32 = 30     // kCGSEventDockControl (main Space-switch event)

    private enum Field {
        static let hidType: UInt32 = 110   // == 23 (kIOHIDEventTypeDockSwipe)
        static let axis: UInt32 = 123      // == 1 horizontal Space switch
        static let progress: UInt32 = 124  // float main-axis progress 0→±1 (must use getDoubleValueField)
        static let phase: UInt32 = 132     // 1=began 2=changed 4=ended 8=cancelled
    }
    private static let kIOHIDEventTypeDockSwipe: Int64 = 23
    private static let axisHorizontal: Int64 = 1
    private static let axisVertical: Int64 = 2   // up/down swipe (Mission Control / App Exposé)
    /// Horizontal (switch Spaces) trigger threshold: fire once |progress| crosses it.
    private static let triggerThreshold = 0.2
    /// Vertical (Mission Control / App Exposé) trigger threshold: much lower, so more sensitive (users reported having to swipe very far, even all the way, to trigger it).
    private static let verticalThreshold = 0.06
    /// Trigger cooldown: minimum gap between two discrete switches, so one physical swipe split into two gestures doesn't switch twice.
    private static let fireCooldown: TimeInterval = 0.35

    /// Check/request Accessibility, a hard requirement for a CGEventTap to intercept gestures (shared with the keyboard capture).
    @discardableResult
    func ensureAccessibility() -> Bool {
        let opt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        return AXIsProcessTrustedWithOptions(opt)
    }

    func start() {
        let mask = CGEventMask(1 << GestureCapture.typeDockControl)   // listen to type=30 only; see the note on the constants
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<GestureCapture>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            NSLog("[RemoteMac] Failed to create gesture CGEventTap (Accessibility permission required)")
            return
        }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.runLoopSource = src
        NSLog("[RemoteMac] Trackpad gesture capture started")
    }

    // MARK: - Field access

    private func intField(_ e: CGEvent, _ raw: UInt32) -> Int64 {
        e.getIntegerValueField(unsafeBitCast(raw, to: CGEventField.self))
    }
    /// Reads a floating-point field (progress). The private field number is converted to CGEventField via `unsafeBitCast`.
    private func dblField(_ e: CGEvent, _ raw: UInt32) -> Double {
        e.getDoubleValueField(unsafeBitCast(raw, to: CGEventField.self))
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let rawType = type.rawValue
        if rawType == CGEventType.tapDisabledByTimeout.rawValue
            || rawType == CGEventType.tapDisabledByUserInput.rawValue {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        let pass = Unmanaged.passUnretained(event)

        // Only handle dockControl (30); pass everything else through (type=29 is no longer subscribed).
        guard rawType == GestureCapture.typeDockControl else { return pass }

        // Not a dock-swipe (hidType 110 != 23): pass through.
        guard intField(event, Field.hidType) == GestureCapture.kIOHIDEventTypeDockSwipe else {
            return pass
        }
        // Only handle horizontal (axis=1, switch Spaces) and vertical (axis=2, Mission Control / App Exposé); pass other axes through.
        let axis = intField(event, Field.axis)
        let isHorizontal = axis == GestureCapture.axisHorizontal
        let isVertical = axis == GestureCapture.axisVertical
        guard isHorizontal || isVertical else { return pass }

        // Not focused: don't consume or send; let the local gesture work as usual, and reset any leftover in-flight state.
        guard shouldCapture() else {
            resetSwipe()
            return pass
        }

        // -- dock-swipe with the remote view focused: consume + threshold trigger --
        let phase = intField(event, Field.phase)
        switch phase {
        case 1:               // began: a new gesture starts → reset the "already fired" flag
            firedThisGesture = false
        case 4, 8:            // ended/cancelled: reset and **consume and return immediately**.
            // Important: never run the trigger check below on the end event. At the end progress≈±1 always
            //    crosses the threshold and would fire a second time → one swipe switches two Spaces
            //    (the real cause of the reported "one swipe switches two screens" bug).
            resetSwipe()
            return nil
        default:             // changed(2) etc.: no extra state needed
            break
        }

        // Threshold trigger (once per gesture). progress must be read as a double; its sign is the direction. Lower vertical threshold = more sensitive.
        if !firedThisGesture {
            let progress = dblField(event, Field.progress)
            let threshold = isHorizontal ? GestureCapture.triggerThreshold : GestureCapture.verticalThreshold
            if abs(progress) >= threshold {
                firedThisGesture = true   // gesture handled (stop checking whether or not the cooldown let it through)
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastFireTime >= GestureCapture.fireCooldown {
                    lastFireTime = now
                    if isHorizontal {
                        // Direction convention: progress<0 → left:true. If it switches the wrong way on real hardware, invert this check.
                        onSwitchSpace?(progress < 0)
                    } else {
                        // Direction convention: progress<0 → up:true (swipe up → Mission Control). If reversed on real hardware, invert this check.
                        onVerticalGesture?(progress < 0)
                    }
                }
            }
        }

        // Consume this dock-swipe (the local Mac doesn't switch Spaces / open Mission Control).
        return nil
    }

    private func resetSwipe() {
        firedThisGesture = false
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let src = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, .commonModes) }
        tap = nil; runLoopSource = nil
        resetSwipe()
    }
}
