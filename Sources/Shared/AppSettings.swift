import Foundation

/// User settings edited in the Settings window, stored in UserDefaults (the fixed pairing secret
/// goes to the Keychain instead).
///
/// Each setting has a `REMOTEMAC_*` environment variable that still wins over the stored value,
/// so scripts and `launchctl setenv` setups keep working; the Settings window shows a setting
/// that the environment overrides as read-only. Unset → the built-in default (and for the relay,
/// `~/.remotemac/relay.conf`, see `RelayConfig`).
enum AppSettings {
    /// The environment, read once (building `ProcessInfo.environment` on every scroll event would be wasteful).
    static let environment = ProcessInfo.processInfo.environment

    private static var defaults: UserDefaults { .standard }

    /// Environment variable names, one per setting.
    enum Variable: String {
        case role = "REMOTEMAC_ROLE"
        case lan = "REMOTEMAC_LAN"
        case relay = "REMOTEMAC_RELAY"
        case secret = "REMOTEMAC_SECRET"
        case scrollScale = "REMOTEMAC_SCROLL_SCALE"
        case fillHeight = "REMOTEMAC_FILL_HEIGHT"
        case smooth = "REMOTEMAC_SMOOTH"
        case wanBitrate = "REMOTEMAC_WAN_BITRATE"
        case wanMaxDimension = "REMOTEMAC_WAN_MAXDIM"
        case adaptive = "REMOTEMAC_ADAPTIVE"
        case keepAwake = "REMOTEMAC_KEEP_AWAKE"
    }

    /// The non-empty value of an environment variable, or nil.
    static func env(_ variable: Variable) -> String? {
        let v = environment[variable.rawValue]?.trimmingCharacters(in: .whitespaces)
        return (v?.isEmpty ?? true) ? nil : v
    }

    /// Whether the environment sets this setting (the Settings window then disables it).
    static func isOverridden(_ variable: Variable) -> Bool { env(variable) != nil }

    // MARK: - Network

    private static let useRelayKey = "remotemac.settings.useRelay"
    private static let relayAddressKey = "remotemac.settings.relayAddress"

    /// Connect through a relay rather than the local network. Never chosen in Settings → whether
    /// relay.conf names a relay (the behavior before Settings existed).
    static var useRelay: Bool {
        get { defaults.object(forKey: useRelayKey) as? Bool ?? (RelayConfig.fileField(0) != nil) }
        set { defaults.set(newValue, forKey: useRelayKey) }
    }

    /// Relay address `host:port`. Never set in Settings → field 1 of relay.conf, if any.
    static var relayAddress: String {
        get { defaults.string(forKey: relayAddressKey) ?? RelayConfig.fileField(0) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespaces), forKey: relayAddressKey) }
    }

    /// Fixed pairing secret for both Macs, in the Keychain. Empty = none (use the generated one).
    static var fixedSecret: String {
        get { ((try? PairingStore.load(.fixed)) ?? nil) ?? "" }
        set {
            let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if v.isEmpty { PairingStore.delete(.fixed) } else { PairingStore.save(v, .fixed) }
        }
    }

    // MARK: - Host

    private static let scrollScaleKey = "remotemac.settings.scrollScale"
    private static let wanBitrateKey = "remotemac.settings.wanBitrate"
    private static let wanMaxDimensionKey = "remotemac.settings.wanMaxDimension"
    private static let adaptiveKey = "remotemac.settings.adaptiveBitrate"
    private static let keepAwakeKey = "remotemac.settings.keepAwake"

    /// Posted when `keepAwake` changes in Settings, so a running Host applies it at once.
    static let keepAwakeDidChange = Notification.Name("remotemac.settings.keepAwakeDidChange")

    static let scrollScaleRange: ClosedRange<Double> = 0.25...5
    static let defaultWANBitrate = 7_000_000

    /// Host scroll speed multiplier (1 = the same feel as on the Controller itself).
    static var scrollScale: Double {
        get {
            let v = env(.scrollScale).flatMap(Double.init) ?? (defaults.object(forKey: scrollScaleKey) as? Double) ?? 1
            return v.isFinite && v > 0 ? min(v, 10) : 1
        }
        set { defaults.set(newValue, forKey: scrollScaleKey) }
    }

    /// Host video bitrate over the relay, in bits per second.
    static var wanBitrate: Int {
        get {
            let v = env(.wanBitrate).flatMap { Int($0) } ?? (defaults.object(forKey: wanBitrateKey) as? Int) ?? defaultWANBitrate
            return v > 0 ? v : defaultWANBitrate
        }
        set { defaults.set(newValue, forKey: wanBitrateKey) }
    }

    /// Host maximum long side over the relay, in pixels; 0 = native resolution.
    static var wanMaxDimension: Int {
        get { max(0, env(.wanMaxDimension).flatMap { Int($0) } ?? defaults.integer(forKey: wanMaxDimensionKey)) }
        set { defaults.set(newValue, forKey: wanMaxDimensionKey) }
    }

    /// Host: lower the bitrate automatically when the connection struggles.
    static var adaptiveBitrate: Bool {
        get { flag(.adaptive, adaptiveKey) }
        set { defaults.set(newValue, forKey: adaptiveKey) }
    }

    /// Host: keep this Mac and its display from idle sleep while the Host runs. On by default:
    /// a sleeping Host can't be reached, and display sleep freezes the picture.
    static var keepAwake: Bool {
        get {
            if let v = env(.keepAwake) { return v == "1" }
            return defaults.object(forKey: keepAwakeKey) as? Bool ?? true
        }
        set {
            defaults.set(newValue, forKey: keepAwakeKey)
            NotificationCenter.default.post(name: keepAwakeDidChange, object: nil)
        }
    }

    // MARK: - Controller

    private static let fillHeightKey = "remotemac.settings.fillHeight"
    private static let smoothKey = "remotemac.settings.smoothPlayback"

    /// Controller: fill the window height and pan at the edges instead of fitting the whole screen.
    static var fillHeight: Bool {
        get { flag(.fillHeight, fillHeightKey) }
        set { defaults.set(newValue, forKey: fillHeightKey) }
    }

    /// Controller: smoother video through a jitter buffer, at the cost of extra latency.
    static var smoothPlayback: Bool {
        get { flag(.smooth, smoothKey) }
        set { defaults.set(newValue, forKey: smoothKey) }
    }

    /// An on/off setting: the environment variable (`1` = on, anything else = off) wins over the stored value.
    private static func flag(_ variable: Variable, _ key: String) -> Bool {
        if let v = env(variable) { return v == "1" }
        return defaults.bool(forKey: key)
    }
}
