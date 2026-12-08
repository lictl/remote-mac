import Foundation
import Security

/// Pairing passphrase: the sole root of end-to-end encryption and authentication (**required**
/// since protocol v2; there is no longer a degraded plaintext or room-code-derived mode).
///
/// Source priority (same on both ends):
///   1. Config: `REMOTEMAC_SECRET` / the fixed secret in Settings / field 2 of `~/.remotemac/relay.conf`
///      (power users, unattended setups);
///   2. Keychain: the host **generates** and stores one on first run; the client stores it after
///      the user pastes it once in the connect window.
///
/// Generated passphrases look like `ABCDE-FGHJK-MNPQR-STUVW`: 20 characters from the same
/// unambiguous 31-letter alphabet as remote codes, about 99 bits of entropy, enough to resist
/// offline guessing. Everything goes through `canonical` (strip whitespace and `-`, uppercase)
/// before comparing or deriving, so case and separators don't matter when users copy it by hand.
enum PairingSecret {
    static let groupCount = 4
    static let groupLength = 5

    static func generate() -> String {
        (0..<groupCount).map { _ in RoomCode.generate(length: groupLength) }.joined(separator: "-")
    }

    /// Canonical form before key derivation: strip whitespace and hyphens, uppercase.
    static func canonical(_ raw: String) -> String {
        String(raw.uppercased().unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) && $0 != "-"
        }.map(Character.init))
    }

    /// Passphrase set explicitly in the config file or environment (takes priority over the keychain).
    static func configured() -> String? {
        guard let s = RelayConfig.configuredSecret(), !canonical(s).isEmpty else { return nil }
        return s
    }
}

/// Minimal keychain wrapper (generic password items in the login keychain). Host and client use
/// separate accounts, so both roles can coexist on one Mac.
enum PairingStore {
    struct Account: Equatable {
        let rawValue: String
        /// The passphrase the host generated for itself.
        static let host = Account(rawValue: "host")
        /// The passphrase the client remembers (WAN; also the single entry older versions used
        /// on the LAN, kept as the fallback from before per-host storage).
        static let client = Account(rawValue: "client")
        /// The fixed secret set in Settings for both roles (takes priority over the ones above).
        static let fixed = Account(rawValue: "fixed")
        /// The passphrase the client remembers for one LAN host (keyed by its Bonjour service name).
        static func client(forHost hostID: String) -> Account { Account(rawValue: "client.host.\(hostID)") }
    }

    private static let service = "icu.lucas.RemoteMac.pairing"

    /// Keychain unavailable (locked, user denied access, ACL mismatch after a signature change...).
    /// Strictly distinct from "no such item": a failed read must never be treated as a first run
    /// that generates a new passphrase. That would silently replace it and break every paired client.
    struct Unavailable: Error { let status: OSStatus }

    /// No item → nil; found → the passphrase; keychain error → throws `Unavailable`.
    static func load(_ account: Account) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            NSLog("[RemoteMac] Keychain read failed: %d", status)
            throw Unavailable(status: status)
        }
        guard let data = item as? Data, let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    static func delete(_ account: Account) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound { NSLog("[RemoteMac] Keychain delete failed: %d", status) }
    }

    @discardableResult
    static func save(_ value: String, _ account: Account) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account.rawValue,
        ]
        let data = Data(value.utf8)
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else {
            NSLog("[RemoteMac] Keychain write failed: %d", status)
            return false
        }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "RemoteMac pairing secret (\(account.rawValue))"
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus != errSecSuccess { NSLog("[RemoteMac] Keychain write failed: %d", addStatus) }
        return addStatus == errSecSuccess
    }
}
