import Foundation

/// 中转控制消息(中转 → 端,**明文**,整条恰好 5 字节):
/// - `ZKRL | present(1B 0/1)`:对端是否在线(被控端/控制端是否配上了)。
/// - `ZKRX | reason(1B)`:中转拒绝本端加入房间(随后断开)。reason 1 = 房间令牌不符
///   (两端配对口令不一致,或远控码已被另一对设备占用)。
///
/// 与端到端协议共存:协议 v2 的每条端到端帧首字节是 `WireType`(0x10..0x20),中转控制帧首字节为 'Z'(0x5A);
/// 再加上"恰好 5 字节 + magic"判定,开箱前即可拣出(中转没有口令、发不了合法密文)。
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

    /// 仅当恰好 5 字节且 magic 匹配才解析(避免误判其它帧)。返回对端是否在线。
    static func decodePresence(_ data: Data) -> Bool? {
        guard data.count == frameLength, Array(data.prefix(4)) == magic else { return nil }
        return data[data.startIndex + 4] != 0
    }

    static func encodeReject(_ reason: RejectReason) -> Data {
        var d = Data(rejectMagic)
        d.append(reason.rawValue)
        return d
    }

    /// 中转拒绝帧;未知 reason 也视为拒绝(按令牌不符处理)。
    static func decodeReject(_ data: Data) -> RejectReason? {
        guard data.count == frameLength, Array(data.prefix(4)) == rejectMagic else { return nil }
        return RejectReason(rawValue: data[data.startIndex + 4]) ?? .tokenMismatch
    }
}
