import Foundation

/// Network-ready audio packet. Shares the connection and length-prefixed framing with `VideoFramePacket`.
/// The client tells audio from video by the 4-byte magic (`ZKV1` = video, `ZKA1` = audio).
///
/// Wire format (little-endian):
/// `magic(4B "ZKA1") | pts(8B Int64) | sampleRate(4B UInt32) | channels(1B) | codec(1B)
///  | frameCount(4B UInt32) | payload(all remaining bytes)`
///
/// - `codec=0` (pcmFloat32): payload = interleaved Float32 PCM, length == frameCount*channels*4 (LAN/fallback).
/// - `codec=1` (aac): payload = one compressed AAC-LC packet (variable length), frameCount=1024 (WAN default, saves bandwidth).
///
/// The payload is everything after the header: StreamFramer's length prefix already bounds the
/// packet, so no separate payload length is needed.
struct AudioPacket: Equatable {
    enum Codec: UInt8 { case pcmFloat32 = 0, aac = 1 }

    /// Presentation timestamp in microseconds.
    let pts: Int64
    /// Sample rate in Hz, e.g. 48000.
    let sampleRate: UInt32
    /// Channel count, e.g. 2.
    let channels: UInt8
    /// Codec.
    let codec: Codec
    /// Sample frames in this packet (PCM = actual count; AAC = 1024).
    let frameCount: UInt32
    /// Payload: interleaved Float32 PCM, or compressed AAC bytes.
    let payload: Data

    static let magic: [UInt8] = [0x5A, 0x4B, 0x41, 0x31] // "ZKA1"

    // MARK: - Encode

    func encode() -> Data {
        var out = Data(capacity: 4 + 8 + 4 + 1 + 1 + 4 + payload.count)
        out.append(contentsOf: AudioPacket.magic)
        out.appendLE(UInt64(bitPattern: pts))
        out.appendLE(sampleRate)
        out.append(channels)
        out.append(codec.rawValue)
        out.appendLE(frameCount)
        out.append(payload)
        return out
    }

    // MARK: - Decode

    /// Returns nil on any out-of-bounds read, bad magic, unknown codec or PCM length mismatch (never reads past the end, never crashes).
    static func decode(_ data: Data) -> AudioPacket? {
        var r = AudioByteReader(data)
        guard let m = r.readBytes(4), Array(m) == magic else { return nil }
        guard let ptsRaw = r.readUInt64LE() else { return nil }
        guard let rate = r.readUInt32LE() else { return nil }
        guard let ch = r.readUInt8() else { return nil }
        guard let codecRaw = r.readUInt8(), let codec = Codec(rawValue: codecRaw) else { return nil }
        guard let frames = r.readUInt32LE() else { return nil }
        guard let payload = r.readRemaining() else { return nil }
        // PCM length must be self-consistent. AAC is variable, but cap it to reject bogus/corrupt
        // oversized packets (1024 stereo AAC-LC samples are at most ~1.5KB).
        if codec == .pcmFloat32, payload.count != Int(frames) * Int(ch) * 4 { return nil }
        if codec == .aac, payload.count > 16384 { return nil }
        return AudioPacket(pts: Int64(bitPattern: ptsRaw), sampleRate: rate, channels: ch,
                           codec: codec, frameCount: frames, payload: payload)
    }
}

// MARK: - Little-endian write helpers

private extension Data {
    mutating func appendLE(_ v: UInt32) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
    mutating func appendLE(_ v: UInt64) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

// MARK: - Bounds-safe byte reader (same shape as VideoFramePacket's, kept private and separate to avoid coupling)

private struct AudioByteReader {
    private let data: Data
    private var offset: Int
    init(_ data: Data) { self.data = data; self.offset = data.startIndex }
    var isAtEnd: Bool { offset == data.endIndex }
    private var remaining: Int { data.endIndex - offset }

    mutating func readBytes(_ count: Int) -> Data? {
        guard count >= 0, count <= remaining else { return nil }
        let start = offset; let end = offset + count; offset = end
        return Data(data[start..<end])
    }
    /// Reads all remaining bytes (may be zero, returning an empty Data).
    mutating func readRemaining() -> Data? { readBytes(remaining) }
    mutating func readUInt8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        let v = data[offset]; offset += 1; return v
    }
    mutating func readUInt32LE() -> UInt32? {
        guard let b = readBytes(4) else { return nil }
        return b.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
    }
    mutating func readUInt64LE() -> UInt64? {
        guard let b = readBytes(8) else { return nil }
        return b.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
    }
}
