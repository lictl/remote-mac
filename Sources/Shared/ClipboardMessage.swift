import Foundation

/// Clipboard sync message (plain text). Shares the connection with video/audio, identified by the 4-byte magic `ZKC1`.
/// Flows both ways (Host↔Client). Wire format: `magic(4B "ZKC1") | UTF-8 text bytes`.
///
/// No clash with InputEvent: its first byte is a tag (1..6), never 'Z' (0x5A), so both can share the back channel.
enum ClipboardMessage {
    static let magic: [UInt8] = [0x5A, 0x4B, 0x43, 0x31] // "ZKC1"

    static func encode(_ text: String) -> Data {
        var d = Data(magic)
        d.append(Data(text.utf8))
        return d
    }

    /// nil on a bad magic; otherwise decodes as UTF-8 (invalid bytes become replacement characters, never fails).
    static func decode(_ data: Data) -> String? {
        guard data.count >= 4, Array(data.prefix(4)) == magic else { return nil }
        return String(decoding: data.dropFirst(4), as: UTF8.self)
    }
}
