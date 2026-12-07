import Foundation

/// Link feedback message (Client→Host): the client reports the **video frame rate it received**
/// over the last second, for the host's adaptive bitrate. Travels on the back channel (shared with
/// input/clipboard), magic `ZKFB`. Wire format: `magic(4B) | fps(2B LE UInt16)`.
///
/// Why report fps: the relay **drops video frames** for a slow downlink (it doesn't apply
/// backpressure to the host), so the host can't see downlink congestion itself, but that
/// congestion lowers the frame rate the client receives. The host compares the fps it sent with
/// the fps the client received; a ratio < 1 means loss/congestion → lower the bitrate (smaller
/// frames → fewer relay drops → client frame rate recovers). It also indirectly reflects uplink congestion.
enum FeedbackMessage {
    static let magic: [UInt8] = [0x5A, 0x4B, 0x46, 0x42] // "ZKFB"

    static func encode(fps: Double) -> Data {
        var d = Data(magic)
        let v = UInt16(max(0, min(65535, fps.rounded())))
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        return d
    }

    static func decode(_ data: Data) -> Double? {
        guard data.count == 6, Array(data.prefix(4)) == magic else { return nil }
        let lo = UInt16(data[data.startIndex + 4])
        let hi = UInt16(data[data.startIndex + 5])
        return Double(lo | (hi << 8))
    }
}
