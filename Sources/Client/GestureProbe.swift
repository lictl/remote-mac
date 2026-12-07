import AppKit
import CoreGraphics

/// Trackpad gesture **diagnostic probe v2** (not production code; enabled only with `REMOTEMAC_GESTURE_PROBE=1`).
///
/// v1 established: dock-swipe (type=30) events can be tapped at both the session and HID level,
/// phase goes 1→2→8, but progress(124)/velocityX(129) read via `getIntegerValueField` are all 0.
/// Strong hypothesis: these are **floating-point fields in −1…1**, truncated to 0 by the int
/// read → the direction is lost.
///
/// v2 goal: **find the field that actually carries left/right direction**. Only a session tap,
/// only type=30; read fields 113…150 with `getDoubleValueField`, **print only non-zero ones**,
/// and read 124/129 as both int and double side by side (to confirm truncation). Swipe slowly
/// left, then right, and see which field's sign flips with direction: that is the direction field.
enum GestureProbe {
    private static var port: CFMachPort?
    private static var source: CFRunLoopSource?
    private static var logged = 0
    private static let maxLog = 400        // runaway guard: stop once reached

    private static let typeDockControl: UInt32 = 30
    // Printed separately; excluded from the non-zero field scan.
    private static let known: Set<UInt32> = [123, 132]

    static func start() {
        emit("============= RemoteMac gesture probe v2 (find the direction field) =============")
        emit("Only dockControl (type=30) events; fields read as doubles; only non-zero fields are printed.")
        emit("Slowly and fully: (1) 3-finger swipe left, pause 1s, (2) 3-finger right, pause, (3) 4-finger left, pause, (4) 4-finger right")
        emit("Look for the f<num> whose sign flips between left and right: that is the direction.")
        emit("=============================================================")

        let mask = CGEventMask(1) << typeDockControl   // type=30 only
        let cb: CGEventTapCallBack = { _, type, event, _ in
            GestureProbe.handle(type: type, event: event)
            return Unmanaged.passUnretained(event)     // observe only, pass through
        }
        guard let p = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: cb, userInfo: nil) else {
            emit("❌ Failed to create the event tap (Accessibility not granted?)")
            return
        }
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, p, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: p, enable: true)
        port = p; source = src
        emit("✅ Event tap enabled (session level, type=30 only). Start swiping…")
    }

    private static func handle(type: CGEventType, event: CGEvent) {
        let raw = type.rawValue
        if raw == CGEventType.tapDisabledByTimeout.rawValue
            || raw == CGEventType.tapDisabledByUserInput.rawValue {
            if let p = port { CGEvent.tapEnable(tap: p, enable: true) }
            return
        }
        guard raw == typeDockControl, logged < maxLog else { return }

        let phase = intField(event, 132)
        let axis = intField(event, 123)

        // Read 124 / 129 as both int and double to test the truncation hypothesis.
        let i124 = intField(event, 124), d124 = dblField(event, 124)
        let i129 = intField(event, 129), d129 = dblField(event, 129)

        // Scan 113…150 and pick out non-zero (double) fields.
        var nonZero: [String] = []
        for f: UInt32 in 113...150 where !known.contains(f) {
            let d = dblField(event, f)
            if d != 0 && d.isFinite {
                nonZero.append("f\(f)=\(fmt(d))")
            }
        }
        let nz = nonZero.isEmpty ? "(no non-zero fields)" : nonZero.joined(separator: " ")
        emit("phase=\(phase) axis=\(axis) | 124[i=\(i124) d=\(fmt(d124))] 129[i=\(i129) d=\(fmt(d129))] | \(nz)")
        logged += 1
        if logged == maxLog { emit("(limit reached, printing stopped; press Ctrl+C to quit)") }
    }

    private static func intField(_ e: CGEvent, _ n: UInt32) -> Int64 {
        e.getIntegerValueField(unsafeBitCast(n, to: CGEventField.self))
    }
    private static func dblField(_ e: CGEvent, _ n: UInt32) -> Double {
        e.getDoubleValueField(unsafeBitCast(n, to: CGEventField.self))
    }
    private static func fmt(_ d: Double) -> String {
        d.isFinite ? String(format: "%.3f", d) : "nan"
    }
    private static func emit(_ s: String) { print(s); NSLog("%@", s) }
}
