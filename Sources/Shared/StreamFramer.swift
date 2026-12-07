import Foundation

/// Length-prefix framer: splits a byte stream back into discrete messages.
///
/// Wire format: `length (4-byte big-endian UInt32) | payload bytes`.
/// The sender prefixes each message with `frame(_:)`; the receiver feeds each received chunk into
/// `append(_:)`, which accumulates an internal buffer and cuts out every complete frame (zero or more).
/// A partial frame stays buffered until more bytes arrive. An empty payload (length == 0) is a valid frame.
///
/// **Length cap (prevents memory exhaustion)**: the length prefix sits **outside** the encrypted channel, in
/// plaintext. A malicious or faulty peer or relay could announce a 4 GB frame and make the receiver hoard bytes
/// forever. A length above `maxFrameLength` (matching MAX_FRAME in remotemac-relay.py) sets `poisoned` and clears
/// the buffer; the stream can no longer be trusted (frame boundaries cannot be recovered), so the caller should
/// disconnect and reconnect (a reconnect gets a fresh framer).
struct StreamFramer {
    /// Maximum payload length per frame. Normal frames are far smaller: a keyframe is a few MB (20 Mbps @ 60 fps), audio/input much less.
    static let maxFrameLength = 16 * 1024 * 1024
    /// The stream is corrupt (see above). Once set, every later `append` is dropped; the caller should disconnect.
    private(set) var poisoned = false
    /// Accumulation buffer: bytes received but not yet cut into a complete frame.
    private var buffer = Data()

    /// Prefixes a message with a 4-byte big-endian length.
    static func frame(_ payload: Data) -> Data {
        var out = Data(capacity: 4 + payload.count)
        let length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: length) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    /// Feeds in a chunk of bytes and returns every complete frame payload it yields (in arrival order).
    mutating func append(_ chunk: Data) -> [Data] {
        guard !poisoned else { return [] }
        // chunk may be a slice with a nonzero startIndex (e.g. .prefix/.suffix); append(Data)
        // copies bytes, so the internal buffer is always 0-based and slice indices don't matter.
        buffer.append(chunk)

        var messages: [Data] = []
        while true {
            // Need the 4-byte header to read the length.
            guard buffer.count >= 4 else { break }
            let length = readBigEndianUInt32(at: buffer.startIndex)
            // Length over the cap: the stream is untrusted and can't be realigned → mark corrupt, clear the buffer; frames already cut are still returned.
            guard Int(length) <= StreamFramer.maxFrameLength else {
                poisoned = true
                buffer = Data()
                return messages
            }
            let frameTotal = 4 + Int(length)
            // The whole frame (header + payload) hasn't arrived yet; wait for more.
            guard buffer.count >= frameTotal else { break }

            let payloadStart = buffer.index(buffer.startIndex, offsetBy: 4)
            let payloadEnd = buffer.index(buffer.startIndex, offsetBy: frameTotal)
            // Copy out an independent payload with 0-based indices.
            messages.append(Data(buffer[payloadStart..<payloadEnd]))

            // Drop the consumed frame; loop over the remaining bytes (which may hold the next frame).
            buffer.removeSubrange(buffer.startIndex..<payloadEnd)
        }
        return messages
    }

    /// Reads a 4-byte big-endian UInt32 at the given buffer offset (caller guarantees >= 4 readable bytes).
    private func readBigEndianUInt32(at start: Data.Index) -> UInt32 {
        let b0 = UInt32(buffer[start])
        let b1 = UInt32(buffer[buffer.index(start, offsetBy: 1)])
        let b2 = UInt32(buffer[buffer.index(start, offsetBy: 2)])
        let b3 = UInt32(buffer[buffer.index(start, offsetBy: 3)])
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }
}
