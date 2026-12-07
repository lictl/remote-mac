import Foundation

/// Keyframe request (Client→Host, back channel, magic `ZKKR`). Wire format: **just the 4-byte magic**, no payload.
///
/// Purpose: when the client can't decode a picture (joined mid-stream before a keyframe, or the
/// decoder lost sync after packet loss), it asks the host for a keyframe, and the host forces an
/// IDR on the next encoded frame. Recovery drops from "wait for the keyframe interval (~1s)" to
/// "next frame". The requester rate-limits (see `ClientConnection.requestKeyframe`); even a storm
/// on the host side only sets the "force keyframe next" flag, which is idempotent with no amplification.
///
/// No clash with other back-channel messages: InputEvent's first byte is a tag (1..6) ≠ 'Z';
/// ZKC1/ZKFB are told apart by their first 4 bytes.
enum KeyframeRequest {
    static let magic: [UInt8] = [0x5A, 0x4B, 0x4B, 0x52] // "ZKKR"

    static func encode() -> Data { Data(magic) }

    /// Counts as a request only if exactly 4 bytes with a matching magic (so other messages sharing the prefix aren't misread).
    static func isRequest(_ data: Data) -> Bool {
        data.count == 4 && Array(data) == magic
    }
}
