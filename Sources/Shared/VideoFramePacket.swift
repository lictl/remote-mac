import Foundation

/// Network-ready video frame packet; also the M3 over-the-network wire format.
///
/// Wire format (little-endian):
/// `magic(4B "ZKV1") | pts(8B Int64) | flags(1B, bit0=keyframe) | paramCount(1B)
///  | [paramLen(4B UInt32) + param bytes]... | nalLen(4B UInt32) + nalData bytes`
struct VideoFramePacket: Equatable {
    /// Presentation timestamp in microseconds.
    let pts: Int64
    /// Whether this is a keyframe (only keyframes carry the VPS/SPS/PPS parameter sets).
    let isKeyframe: Bool
    /// Parameter sets (VPS/SPS/PPS); non-empty only for keyframes.
    let parameterSets: [Data]
    /// NAL data with AVCC length prefixes.
    let nalData: Data

    static let magic: [UInt8] = [0x5A, 0x4B, 0x56, 0x31] // "ZKV1"

    // MARK: - Encode

    func encode() -> Data {
        var out = Data()
        out.append(contentsOf: VideoFramePacket.magic)
        out.appendLittleEndian(UInt64(bitPattern: pts))
        out.append(isKeyframe ? 0x01 : 0x00)
        out.append(UInt8(parameterSets.count)) // paramCount(1B) → at most 255, plenty
        for set in parameterSets {
            out.appendLittleEndian(UInt32(set.count))
            out.append(set)
        }
        out.appendLittleEndian(UInt32(nalData.count))
        out.append(nalData)
        return out
    }

    // MARK: - Decode

    /// Returns nil on any out-of-bounds read, bad magic or length mismatch (never crashes, never reads past the end).
    static func decode(_ data: Data) -> VideoFramePacket? {
        var reader = ByteReader(data)

        guard let magicBytes = reader.readBytes(4), Array(magicBytes) == magic else { return nil }
        guard let ptsRaw = reader.readUInt64LE() else { return nil }
        guard let flags = reader.readUInt8() else { return nil }
        guard let paramCount = reader.readUInt8() else { return nil }

        var sets: [Data] = []
        sets.reserveCapacity(Int(paramCount))
        for _ in 0..<Int(paramCount) {
            guard let len = reader.readUInt32LE(),
                  let bytes = reader.readBytes(Int(len)) else { return nil }
            sets.append(bytes)
        }

        guard let nalLen = reader.readUInt32LE(),
              let nal = reader.readBytes(Int(nalLen)) else { return nil }

        // Must consume exactly all bytes (nothing left over after nalLen).
        guard reader.isAtEnd else { return nil }

        return VideoFramePacket(
            pts: Int64(bitPattern: ptsRaw),
            isKeyframe: (flags & 0x01) != 0,
            parameterSets: sets,
            nalData: nal)
    }
}

// MARK: - Little-endian write helpers

private extension Data {
    mutating func appendLittleEndian(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
    mutating func appendLittleEndian(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

// MARK: - Bounds-safe byte reader

/// Sequential cursor reader. Every read returns nil when out of bounds and never accesses past the end.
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
        // Copy into standalone Data with zero-based indices, so callers never depend on the original slice's index base.
        return Data(data[start..<end])
    }

    mutating func readUInt8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        let value = data[offset]
        offset += 1
        return value
    }

    mutating func readUInt32LE() -> UInt32? {
        guard let bytes = readBytes(4) else { return nil }
        return bytes.withUnsafeBytes { raw in
            raw.loadUnaligned(as: UInt32.self).littleEndian
        }
    }

    mutating func readUInt64LE() -> UInt64? {
        guard let bytes = readBytes(8) else { return nil }
        return bytes.withUnsafeBytes { raw in
            raw.loadUnaligned(as: UInt64.self).littleEndian
        }
    }
}
