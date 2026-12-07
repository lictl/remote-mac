import Foundation
import Security

/// 配对口令 —— 端到端加密与认证的唯一根(协议 v2 起**必需**,不再有明文/房间码派生的退化模式)。
///
/// 来源优先级(两端相同):
///   1. 配置:`REMOTEMAC_SECRET` / `~/.remotemac/relay.conf` 第 2 字段(高级用户、无人值守部署);
///   2. 钥匙串:被控端首次运行**自动生成**并存下;控制端在连接窗口粘贴一次后存下。
///
/// 生成的口令形如 `ABCDE-FGHJK-MNPQR-STUVW`:20 个字符取自远控码同一套去歧义字母表(31 个),
/// 约 99 bit 熵——足以抵抗离线猜测。比较/派生前统一 `canonical`(去空白与 `-`、转大写),
/// 用户手抄时大小写/分隔符不影响。
enum PairingSecret {
    static let groupCount = 4
    static let groupLength = 5

    static func generate() -> String {
        (0..<groupCount).map { _ in RoomCode.generate(length: groupLength) }.joined(separator: "-")
    }

    /// 派生密钥前的规范形式:去掉空白与连字符,转大写。
    static func canonical(_ raw: String) -> String {
        String(raw.uppercased().unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) && $0 != "-"
        }.map(Character.init))
    }

    /// 配置文件/环境变量里显式设置的口令(有则优先于钥匙串)。
    static func configured() -> String? {
        guard let s = RelayConfig.configuredSecret(), !canonical(s).isEmpty else { return nil }
        return s
    }
}

/// 极简钥匙串封装(登录钥匙串里的通用密码项)。被控端与控制端各用一个 account,同一台 Mac 两种角色互不干扰。
enum PairingStore {
    struct Account: Equatable {
        let rawValue: String
        /// 被控端自己生成的口令。
        static let host = Account(rawValue: "host")
        /// 控制端记住的口令(外网;也是旧版本局域网用的单一条目,作为按被控端存储前的回落)。
        static let client = Account(rawValue: "client")
        /// 控制端为某台局域网被控端(按其 Bonjour 服务名)记住的口令。
        static func client(forHost hostID: String) -> Account { Account(rawValue: "client.host.\(hostID)") }
    }

    private static let service = "icu.lucas.RemoteMac.pairing"

    /// 钥匙串不可用(锁定、用户拒绝授权、签名变化导致 ACL 不符…)。与"没有这一项"严格区分:
    /// 读失败时绝不能当成首次运行去生成新口令——那会悄悄换掉口令,所有已配对的控制端全部失效。
    struct Unavailable: Error { let status: OSStatus }

    /// 没有这一项 → nil;读到 → 口令;钥匙串出错 → 抛 `Unavailable`。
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
            NSLog("[RemoteMac] 钥匙串读取失败: %d", status)
            throw Unavailable(status: status)
        }
        guard let data = item as? Data, let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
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
            NSLog("[RemoteMac] 钥匙串写入失败: %d", status)
            return false
        }
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = "RemoteMac pairing secret (\(account.rawValue))"
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus != errSecSuccess { NSLog("[RemoteMac] 钥匙串写入失败: %d", addStatus) }
        return addStatus == errSecSuccess
    }
}
