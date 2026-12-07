import Foundation

/// 跟踪"按下未抬起"的键与鼠标键,供会话结束/失焦时补发抬起 —— 防止被控端卡键(⌘/⇧ 常按、拖拽不松)。
///
/// 两端各用一份:
/// - 控制端:记录**已发出**的输入;会话窗失焦/关闭时把补发的抬起事件发给被控端(此后的真实 keyUp 会落到本机)。
/// - 被控端:记录**已注入**的输入;会话断开/被替换时直接本地注入抬起(链路断了,控制端的抬起永远到不了)。
///
/// Caps Lock 是锁定态而非"按住",不跟踪(补发会把用户的大写锁定翻转)。
struct HeldInputTracker {
    private static let capsLock: UInt16 = 57
    /// 修饰键虚拟键码:⌘ 55/54、⇧ 56/60、⌥ 58/61、⌃ 59/62、fn 63。
    private static let modifierKeys: Set<UInt16> = [54, 55, 56, 58, 59, 60, 61, 62, 63]

    private(set) var keys: Set<UInt16> = []
    private(set) var buttons: Set<UInt8> = []

    var isEmpty: Bool { keys.isEmpty && buttons.isEmpty }

    mutating func record(_ event: InputEvent) {
        switch event {
        case .key(let code, let down, _):
            guard code != Self.capsLock else { return }
            if down { keys.insert(code) } else { keys.remove(code) }
        case .mouseButton(let button, let down):
            if down { buttons.insert(button) } else { buttons.remove(button) }
        default:
            break
        }
    }

    /// 生成所有补发的抬起事件并清空:先普通键,再修饰键(避免普通键抬起时被当成带修饰的组合),最后鼠标键。
    mutating func releaseAll() -> [InputEvent] {
        let plain = keys.subtracting(Self.modifierKeys).sorted()
        let mods = keys.intersection(Self.modifierKeys).sorted()
        var out: [InputEvent] = (plain + mods).map { .key(keyCode: $0, down: false, modifiers: 0) }
        out += buttons.sorted().map { .mouseButton(button: $0, down: false) }
        keys.removeAll()
        buttons.removeAll()
        return out
    }
}
