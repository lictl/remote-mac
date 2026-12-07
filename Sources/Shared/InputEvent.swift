import Foundation

/// Input event: the payload of the Client→Host reverse channel (the direction implies the type, distinguishing it from video frames).
///
/// Coordinates are normalized to 0..1 on the Client (relative to the video content area, after letterbox correction);
/// the Host maps them back to main-display pixels for injection.
///
/// Wire format: `tag (1B) | per-case fields`.
/// - `mouseMove(nx,ny)`   tag=1: nx (Float64 big-endian) + ny (Float64 big-endian)
/// - `mouseButton(button,down)` tag=2: button (1B) + down (1B, 0/1)
/// - `scroll(dx,dy,precise,phase,momentum)` tag=3: dx (Float64 big-endian) + dy (Float64 big-endian)
///   + precise (1B: 1 = pixel-level deltas from a trackpad/Magic Mouse, 0 = wheel "lines") + phase (1B, CGScrollPhase)
///   + momentum (1B, CGMomentumScrollPhase). phase/momentum let the host treat it as a real trackpad gesture
///   (continuous scrolling, inertia, bounce) instead of a series of wheel "clicks", which the host would **accelerate again** and overscroll.
/// - `key(keyCode,down,modifiers)` tag=4: keyCode (2B big-endian) + down (1B) + modifiers (8B big-endian)
/// - `switchSpace(left)`  tag=5: left (1B, 0/1). The discrete "switch Spaces" intent of one complete horizontal gesture;
///   left = left/right direction, mapped on the Host to Ctrl+←/→ (via AppleScript).
/// - `missionControl(up)` tag=6: up (1B, 0/1). One complete **vertical** gesture: up = swipe up → Mission Control (Ctrl+↑),
///   swipe down → application windows/App Exposé (Ctrl+↓); the Host sends it via System Events.
///
/// Float64 goes through `bitPattern` to UInt64 and is written big-endian, so byte order is deterministic across machines.
enum InputEvent: Equatable {
    case mouseMove(nx: Double, ny: Double)
    case mouseButton(button: UInt8, down: Bool)
    case scroll(dx: Double, dy: Double, precise: Bool = true, phase: UInt8 = 0, momentum: UInt8 = 0)
    case key(keyCode: UInt16, down: Bool, modifiers: UInt64)
    case switchSpace(left: Bool)
    case missionControl(up: Bool)

    private enum Tag: UInt8 {
        case mouseMove = 1
        case mouseButton = 2
        case scroll = 3
        case key = 4
        case switchSpace = 5
        case missionControl = 6
    }

    // MARK: - Encode

    func encode() -> Data {
        var out = Data()
        switch self {
        case .mouseMove(let nx, let ny):
            out.append(Tag.mouseMove.rawValue)
            out.appendBigEndian(nx.bitPattern)
            out.appendBigEndian(ny.bitPattern)
        case .mouseButton(let button, let down):
            out.append(Tag.mouseButton.rawValue)
            out.append(button)
            out.append(down ? 1 : 0)
        case .scroll(let dx, let dy, let precise, let phase, let momentum):
            out.append(Tag.scroll.rawValue)
            out.appendBigEndian(dx.bitPattern)
            out.appendBigEndian(dy.bitPattern)
            out.append(precise ? 1 : 0)
            out.append(phase)
            out.append(momentum)
        case .key(let keyCode, let down, let modifiers):
            out.append(Tag.key.rawValue)
            out.appendBigEndian(keyCode)
            out.append(down ? 1 : 0)
            out.appendBigEndian(modifiers)
        case .switchSpace(let left):
            out.append(Tag.switchSpace.rawValue)
            out.append(left ? 1 : 0)
        case .missionControl(let up):
            out.append(Tag.missionControl.rawValue)
            out.append(up ? 1 : 0)
        }
        return out
    }

    // MARK: - Decode

    /// A bad tag, truncation (any field incomplete), or trailing bytes all return nil (never reads out of bounds).
    static func decode(_ data: Data) -> InputEvent? {
        var reader = ByteReader(data)
        guard let tagRaw = reader.readUInt8(), let tag = Tag(rawValue: tagRaw) else { return nil }

        let event: InputEvent
        switch tag {
        case .mouseMove:
            guard let nxBits = reader.readUInt64BE(), let nyBits = reader.readUInt64BE() else { return nil }
            event = .mouseMove(nx: Double(bitPattern: nxBits), ny: Double(bitPattern: nyBits))
        case .mouseButton:
            guard let button = reader.readUInt8(), let downRaw = reader.readUInt8() else { return nil }
            event = .mouseButton(button: button, down: downRaw != 0)
        case .scroll:
            guard let dxBits = reader.readUInt64BE(), let dyBits = reader.readUInt64BE(),
                  let preciseRaw = reader.readUInt8(), let phase = reader.readUInt8(),
                  let momentum = reader.readUInt8() else { return nil }
            event = .scroll(dx: Double(bitPattern: dxBits), dy: Double(bitPattern: dyBits),
                            precise: preciseRaw != 0, phase: phase, momentum: momentum)
        case .key:
            guard let keyCode = reader.readUInt16BE(),
                  let downRaw = reader.readUInt8(),
                  let modifiers = reader.readUInt64BE() else { return nil }
            event = .key(keyCode: keyCode, down: downRaw != 0, modifiers: modifiers)
        case .switchSpace:
            guard let leftRaw = reader.readUInt8() else { return nil }
            event = .switchSpace(left: leftRaw != 0)
        case .missionControl:
            guard let upRaw = reader.readUInt8() else { return nil }
            event = .missionControl(up: upRaw != 0)
        }

        // Must consume exactly all bytes (so extra stuffed bytes are not accepted as a valid frame).
        guard reader.isAtEnd else { return nil }
        return event
    }
}

// MARK: - Big-endian write helpers

private extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
    mutating func appendBigEndian(_ value: UInt64) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}

// MARK: - Bounds-safe byte reader (big-endian)

/// Sequential cursor reader. Every read returns nil when out of bounds and never accesses out of range.
private struct ByteReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    var isAtEnd: Bool { offset == data.endIndex }

    private var remaining: Int { data.endIndex - offset }

    mutating func readBytes(_ count: Int) -> Data? {
        guard count >= 0, count <= remaining else { return nil }
        let start = offset
        let end = offset + count
        offset = end
        return Data(data[start..<end])
    }

    mutating func readUInt8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        let value = data[offset]
        offset += 1
        return value
    }

    mutating func readUInt16BE() -> UInt16? {
        guard let bytes = readBytes(2) else { return nil }
        return bytes.withUnsafeBytes { raw in
            raw.loadUnaligned(as: UInt16.self).bigEndian
        }
    }

    mutating func readUInt64BE() -> UInt64? {
        guard let bytes = readBytes(8) else { return nil }
        return bytes.withUnsafeBytes { raw in
            raw.loadUnaligned(as: UInt64.self).bigEndian
        }
    }
}
