import Foundation

/// Tracks keys and mouse buttons that are down but not yet released, so releases can be sent when
/// a session ends or loses focus. Prevents stuck input on the host (⌘/⇧ held, drags that never let go).
///
/// Each side keeps one:
/// - Client: records input it **sent**; when the session window loses focus or closes, it sends
///   the synthesized releases to the host (the real keyUp will land on the local Mac after that).
/// - Host: records input it **injected**; when the session drops or is replaced, it injects the
///   releases locally (the link is gone, so the client's releases will never arrive).
///
/// Caps Lock is a lock state, not "held", so it isn't tracked (a synthesized release would toggle the user's caps lock).
struct HeldInputTracker {
    private static let capsLock: UInt16 = 57
    /// Modifier virtual key codes: ⌘ 55/54, ⇧ 56/60, ⌥ 58/61, ⌃ 59/62, fn 63.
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

    /// Produces all synthesized release events and clears the state: plain keys first, then
    /// modifiers (so a plain key's release isn't read as a modified combo), then mouse buttons.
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
