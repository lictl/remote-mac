import AppKit
import CoreGraphics

/// 触控板手势**诊断探针 v2**(非生产代码,只在 `REMOTEMAC_GESTURE_PROBE=1` 时启用)。
///
/// v1 已证实:dock-swipe(type=30)事件 session/HID 两层都能 tap 到,phase 走 1→2→8,
/// 而 progress(124)/velocityX(129) 用 `getIntegerValueField` 读全是 0。
/// 强假设:这些是 **−1…1 的浮点字段**,被 int 读取截断成 0 → 方向丢失。
///
/// v2 目标:**定位真正承载「左/右方向」的字段**。只挂 session tap、只看 type=30、
/// 把 113…150 一圈字段用 `getDoubleValueField` 读出来、**只打非零的**,并把 124/129
/// 同时用 int 和 double 读出来对照(验证截断)。做一次缓慢的左滑、右滑,
/// 看哪个字段的符号随方向翻转 —— 那就是方向字段。
enum GestureProbe {
    private static var port: CFMachPort?
    private static var source: CFRunLoopSource?
    private static var logged = 0
    private static let maxLog = 400        // 防跑飞:打满即停

    private static let typeDockControl: UInt32 = 30
    // 已单独打印,不参与「非零字段」扫描。
    private static let known: Set<UInt32> = [123, 132]

    static func start() {
        emit("============= RemoteMac gesture probe v2 (find the direction field) =============")
        emit("Only dockControl (type=30) events; fields read as doubles; only non-zero fields are printed.")
        emit("Slowly and fully: (1) 3-finger swipe left, pause 1s, (2) 3-finger right, pause, (3) 4-finger left, pause, (4) 4-finger right")
        emit("Look for the f<num> whose sign flips between left and right: that is the direction.")
        emit("=============================================================")

        let mask = CGEventMask(1) << typeDockControl   // 只要 type=30
        let cb: CGEventTapCallBack = { _, type, event, _ in
            GestureProbe.handle(type: type, event: event)
            return Unmanaged.passUnretained(event)     // 纯观察,放行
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

        // 124 / 129 同时 int+double 读,验证「截断」假设。
        let i124 = intField(event, 124), d124 = dblField(event, 124)
        let i129 = intField(event, 129), d129 = dblField(event, 129)

        // 113…150 扫描,挑出非零(double)字段。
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
