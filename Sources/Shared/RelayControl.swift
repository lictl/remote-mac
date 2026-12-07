import Foundation

/// Relay control messages (relay → endpoint, **plaintext**, exactly 5 bytes each):
/// - `ZKRL | present(1B 0/1)`: whether the peer is online (whether host and client are paired up).
/// - `ZKRX | reason(1B)`: the relay refuses to let this endpoint join the room (then disconnects).
///   reason 1 = room token mismatch (the two ends' pairing passphrases differ, or the remote code
///   is already taken by another pair of devices).
///
/// Coexists with the end-to-end protocol: every protocol v2 end-to-end frame starts with a
/// `WireType` byte (0x10..0x20), while relay control frames start with 'Z' (0x5A). Together with
/// the "exactly 5 bytes + magic" check, they can be picked out before decryption (the relay has no
/// passphrase and cannot send valid ciphertext).
enum RelayControl {
    static let magic: [UInt8] = [0x5A, 0x4B, 0x52, 0x4C]        // "ZKRL"
    static let rejectMagic: [UInt8] = [0x5A, 0x4B, 0x52, 0x58]  // "ZKRX"
    static let frameLength = 5

    enum RejectReason: UInt8 {
        case tokenMismatch = 1
    }

    static func encodePresence(_ present: Bool) -> Data {
        var d = Data(magic)
        d.append(present ? 1 : 0)
        return d
    }

    /// Parses only exactly 5 bytes with a matching magic (so other frames are never misread). Returns whether the peer is online.
    static func decodePresence(_ data: Data) -> Bool? {
        guard data.count == frameLength, Array(data.prefix(4)) == magic else { return nil }
        return data[data.startIndex + 4] != 0
    }

    static func encodeReject(_ reason: RejectReason) -> Data {
        var d = Data(rejectMagic)
        d.append(reason.rawValue)
        return d
    }

    /// Relay reject frame; an unknown reason still counts as a rejection (treated as token mismatch).
    static func decodeReject(_ data: Data) -> RejectReason? {
        guard data.count == frameLength, Array(data.prefix(4)) == rejectMagic else { return nil }
        return RejectReason(rawValue: data[data.startIndex + 4]) ?? .tokenMismatch
    }
}
