import Foundation

/// 外网中转配置 —— **中转地址 + 远控码(房间)**。远控码是**动态的**(被控端生成/刷新、控制端输入),
/// 由两端 `with(room:)` 填入。端到端口令不在这里,见 `PairingSecret`(本文件只负责读配置文件字段)。
///
/// **无内置中转**:不配置任何东西时走局域网(Bonjour),开箱即用、不需要服务器。
/// 外网使用请指向你**自建**的中转(见 `server/remotemac-relay.py`),来源(优先级:env > `~/.remotemac/relay.conf`):
///   地址:`REMOTEMAC_RELAY=ip:port` / relay.conf 第 1 字段(未配置 → 局域网)
///   口令:`REMOTEMAC_SECRET` / relay.conf 第 2 字段(可选;不配则用钥匙串里的配对口令,见 `PairingSecret`)
///   固定码:`REMOTEMAC_ROOM`(可选,测试用;默认空 → 动态生成/输入)
/// `REMOTEMAC_LAN=1` → 强制走局域网 Bonjour。
///
/// 连上中转后先发握手 `ZKRELAY <HOST|CLIENT> <ROOM> <TOKEN>\n`,之后即端到端加密字节流。
/// TOKEN 由配对口令派生(`PairingKeys.relayToken`):中转据此拒绝"只知道远控码"的陌生人,
/// 但推不出会话密钥;口令本身绝不上链路。
struct RelayConfig {
    let host: String
    let port: UInt16
    /// 配对码(动态):被控端生成、控制端输入。`load()` 出来通常为空,两端 `with(room:)` 填。
    let room: String

    /// 解析中转地址(房间码动态,不在此)。
    /// 未显式配置中转地址(env `REMOTEMAC_RELAY` 或 `~/.remotemac/relay.conf` 第 1 字段)→ nil → 走局域网 Bonjour。
    /// `REMOTEMAC_LAN=1` 亦强制 nil。**不内置任何中转地址**:外网请指向自建中转。
    static func load() -> RelayConfig? {
        let env = ProcessInfo.processInfo.environment
        if env["REMOTEMAC_LAN"] == "1" { return nil }

        guard let relay = clean(env["REMOTEMAC_RELAY"]) ?? fileField(0),
              let (host, port) = parseAddr(relay) else { return nil }

        let room = clean(env["REMOTEMAC_ROOM"]) ?? ""
        return RelayConfig(host: host, port: port, room: room)
    }

    /// 配置里显式设置的端到端口令:`REMOTEMAC_SECRET` / relay.conf 第 2 字段(局域网/外网通用)。
    /// 没配 → nil,由 `PairingSecret` 回落到钥匙串里的配对口令。
    static func configuredSecret() -> String? {
        let env = ProcessInfo.processInfo.environment
        return clean(env["REMOTEMAC_SECRET"]) ?? clean(fileField(1))
    }

    /// relay.conf 首行有效配置的第 index 个字段(空格分隔;# 注释/空行跳过)。无则 nil。
    private static func fileField(_ index: Int) -> String? {
        let path = (NSHomeDirectory() as NSString).appendingPathComponent(".remotemac/relay.conf")
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        for raw in content.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let fields = line.split(separator: " ").filter { !$0.isEmpty }
            return index < fields.count ? String(fields[index]) : nil
        }
        return nil
    }

    private static func parseAddr(_ s: String) -> (String, UInt16)? {
        let parts = s.split(separator: ":")
        guard parts.count == 2, !parts[0].isEmpty, let port = UInt16(parts[1]) else { return nil }
        return (String(parts[0]), port)
    }

    private static func clean(_ s: String?) -> String? {
        let t = s?.trimmingCharacters(in: .whitespaces)
        return (t?.isEmpty ?? true) ? nil : t
    }

    /// 换房间(远控码)生成新配置,地址不变。被控端刷新码 / 控制端输码都用它。
    func with(room newRoom: String) -> RelayConfig {
        RelayConfig(host: host, port: port, room: newRoom)
    }

    /// 握手行字节(含结尾换行)。role 为 "HOST" 或 "CLIENT";token 见 `PairingKeys.relayToken`。
    func handshake(role: String, keys: PairingKeys) -> Data {
        Data("ZKRELAY \(role) \(room) \(keys.relayToken(room: room))\n".utf8)
    }
}
