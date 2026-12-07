import Foundation

/// Remote code generation: the host generates a random, readable, non-hardcoded code each time (or on refresh).
/// The alphabet drops confusable characters (0/O/1/I/L) and is all uppercase; 6 characters ≈ 30
/// bits, enough for a session-level pairing code, and it **changes on every refresh** (the old code
/// stops working immediately), which is safer than a fixed code.
enum RoomCode {
    private static let alphabet = Array("23456789ABCDEFGHJKMNPQRSTUVWXYZ")

    static func generate(length: Int = 6) -> String {
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &rng)] })
    }

    /// Normalizes user input: trim whitespace, uppercase (matches generation, so a case mismatch can't block connecting).
    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}
