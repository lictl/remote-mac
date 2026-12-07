import Foundation
import Network

/// LAN service conventions + host identity.
///
/// The host advertises its Bonjour service under **the Mac's computer name** (easy to recognize in
/// the client's list; the client remembers passphrases by this name). The TXT record also carries
/// a stable ID and protocol version for future use (the client doesn't rely on it today:
/// NWBrowser's TXT browsing is unreliable).
enum LANService {
    static let type = "_remotemac._tcp"
    static let idKey = "id"
    static let versionKey = "v"
    static let protocolVersion = "2"

    static func txtRecord(hostID: String) -> NWTXTRecord {
        NWTXTRecord([idKey: hostID, versionKey: protocolVersion])
    }
}

enum HostIdentity {
    private static let idDefaultsKey = "remotemac.hostID"

    /// This Mac's stable ID as a host (UUID, generated and saved on first read).
    static var id: String {
        if let existing = UserDefaults.standard.string(forKey: idDefaultsKey), !existing.isEmpty { return existing }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: idDefaultsKey)
        return fresh
    }

    /// Name to advertise and display: the computer name from System Settings › General › About.
    static var displayName: String {
        let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Mac" : name
    }
}
