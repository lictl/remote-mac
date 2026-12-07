import Foundation
import Network

/// 局域网服务约定 + 被控端身份。
///
/// 被控端用 **Mac 的电脑名** 广播 Bonjour 服务(控制端列表里一眼认出是哪台;控制端按这个名字记口令)。
/// TXT 记录另带稳定 ID 与协议版本,供日后使用(当前控制端不依赖它:NWBrowser 的 TXT 浏览不可靠)。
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

    /// 本机作为被控端的稳定 ID(UUID,首次读取时生成并保存)。
    static var id: String {
        if let existing = UserDefaults.standard.string(forKey: idDefaultsKey), !existing.isEmpty { return existing }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: idDefaultsKey)
        return fresh
    }

    /// 广播/展示用名字:「系统设置 › 通用 › 关于本机」里的电脑名。
    static var displayName: String {
        let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Mac" : name
    }
}
