import CryptoKit
import Foundation

// MARK: - 协议 v2:认证握手 + 会话密钥 + 计数器 nonce
//
// ## 为什么不是 TLS
// 中转按【整帧】切分/丢帧(慢下行丢视频帧保实时、中途加入从帧边界对齐)。TLS 记录是链式的,
// 中转既不能丢也不能从中途接入 → 所以保留"每帧独立 AEAD",只在其前面加一个**每连接**的认证握手。
//
// ## 线格式(长度前缀分帧之内;中转控制帧 ZKRL/ZKRX 以 'Z'=0x5A 开头,与下表不撞)
//   HELLO     C→H  0x10 | ver(1)=2 | nonceC(32)
//   CHALLENGE H→C  0x11 | nonceC(32) | nonceH(32) | macH(32)   macH = HMAC(auth, "H" | nonceC | nonceH)
//                  (回显 nonceC:Client 重试换了 nonce 后,迟到的旧 CHALLENGE 可识别为"过期"而非"口令错")
//   CONFIRM   C→H  0x12 | macC(32)                    macC = HMAC(auth, "C" | nonceC | nonceH)
//   DATA      双向  0x20 | counter(8 BE) | ciphertext | tag(16)
//
// ## 性质
// - **先认证后生效**:Host 只有在 CONFIRM 验过之后才把一条连接当"控制端"——之前它既不能注入输入,
//   也不能顶掉现有会话(修复"任何人连上即可控制/踢人")。
// - Client 先验 Host 的 macH 再发 macC:冒充 Host 的一方拿不到任何可离线爆破的材料。
// - 会话密钥 = HKDF(master, salt: nonceC‖nonceH),两个方向各一把 → 每次会话密钥都不同,
//   跨会话重放必然开箱失败;方向分钥替代了 v1 的方向 AAD(反射同样开不了)。
// - DATA 用 **严格递增计数器** 作 nonce:同会话内重放/回退帧被拒;中转丢帧只造成计数器"跳号",允许。
// - 口令为 Host 生成的 ~99bit 随机码(`PairingSecret.generate`),HKDF 足够;自定义口令须足够长:
//   冒充 Client 的一方可拿到 macH、链路窃听者可拿到明文的中转房间令牌,二者都能用来**离线猜测**
//   低熵口令。

/// 线上消息类型(每条非中转帧的首字节)。
enum WireType: UInt8 {
    case hello = 0x10
    case challenge = 0x11
    case confirm = 0x12
    case data = 0x20
}

/// 由配对口令派生的长期密钥材料(两端各自本地计算,口令本身绝不上链路)。
struct PairingKeys {
    private let master: SymmetricKey
    private let authKey: SymmetricKey
    private let relayKey: SymmetricKey

    init(secret: String) {
        let ikm = SymmetricKey(data: Data(PairingSecret.canonical(secret).utf8))
        let master = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Data("remotemac-v2".utf8),
                                            info: Data("master".utf8), outputByteCount: 32)
        self.master = master
        self.authKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: Data(),
                                              info: Data("handshake-auth".utf8), outputByteCount: 32)
        self.relayKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: Data(),
                                               info: Data("relay-room-token".utf8), outputByteCount: 32)
    }

    /// 中转房间令牌(32 位十六进制)。中转用它区分"同一对配对设备"与"只知道远控码的陌生人":
    /// 令牌不符的一方不能加入、更不能顶掉在场的一方。由口令派生,中转拿到它也推不出会话密钥。
    func relayToken(room: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(room.utf8), using: relayKey)
        return Data(mac).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    fileprivate func handshakeMAC(_ label: String, nonceC: Data, nonceH: Data) -> Data {
        var msg = Data(label.utf8)
        msg.append(nonceC)
        msg.append(nonceH)
        return Data(HMAC<SHA256>.authenticationCode(for: msg, using: authKey))
    }

    fileprivate func verifyHandshakeMAC(_ mac: Data, _ label: String, nonceC: Data, nonceH: Data) -> Bool {
        var msg = Data(label.utf8)
        msg.append(nonceC)
        msg.append(nonceH)
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: msg, using: authKey)  // 常数时间比较
    }

    fileprivate func sessionKeys(nonceC: Data, nonceH: Data) -> (h2c: SymmetricKey, c2h: SymmetricKey) {
        var salt = nonceC
        salt.append(nonceH)
        func derive(_ info: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: salt, info: Data(info.utf8), outputByteCount: 32)
        }
        return (derive("session-h2c"), derive("session-c2h"))
    }
}

enum Handshake {
    static let version: UInt8 = 2
    static let nonceLength = 32
    static let macLength = 32

    static func randomNonce() -> Data {
        var bytes = [UInt8](repeating: 0, count: nonceLength)
        var rng = SystemRandomNumberGenerator()
        for i in bytes.indices { bytes[i] = rng.next() }
        return Data(bytes)
    }

    /// 帧首字节类型(空帧/未知类型 → nil)。
    static func type(of frame: Data) -> WireType? {
        frame.first.flatMap(WireType.init(rawValue:))
    }
}

/// Client 侧握手:发 HELLO → 验 CHALLENGE → 回 CONFIRM 并得到会话。每次尝试一个新实例(新 nonce)。
struct ClientHandshake {
    enum Outcome {
        case established(confirm: Data, session: SecureSession)
        /// Host 的 MAC 验不过 = 两端口令不一致(或对端不是你的被控端)。
        case wrongSecret
        /// 回应的是本端之前某次(已被重试取代的)HELLO:忽略即可,不是口令问题。
        case stale
        case malformed
    }

    private let keys: PairingKeys
    let nonceC: Data

    init(keys: PairingKeys, nonceC: Data = Handshake.randomNonce()) {
        self.keys = keys
        self.nonceC = nonceC
    }

    var helloMessage: Data {
        var d = Data([WireType.hello.rawValue, Handshake.version])
        d.append(nonceC)
        return d
    }

    func handleChallenge(_ frame: Data) -> Outcome {
        let f = Data(frame)   // 索引归零
        let n = Handshake.nonceLength
        guard f.count == 1 + 2 * n + Handshake.macLength,
              f[0] == WireType.challenge.rawValue else { return .malformed }
        guard f.subdata(in: 1..<(1 + n)) == nonceC else { return .stale }
        let nonceH = f.subdata(in: (1 + n)..<(1 + 2 * n))
        let macH = f.subdata(in: (1 + 2 * n)..<f.count)
        guard keys.verifyHandshakeMAC(macH, "H", nonceC: nonceC, nonceH: nonceH) else { return .wrongSecret }
        var confirm = Data([WireType.confirm.rawValue])
        confirm.append(keys.handshakeMAC("C", nonceC: nonceC, nonceH: nonceH))
        let k = keys.sessionKeys(nonceC: nonceC, nonceH: nonceH)
        return .established(confirm: confirm, session: SecureSession(sendKey: k.c2h, receiveKey: k.h2c))
    }
}

/// Host 侧握手:收 HELLO(构造)→ 发 CHALLENGE → 验 CONFIRM 得到会话。
struct HostHandshake {
    private let keys: PairingKeys
    private let nonceC: Data
    private let nonceH: Data

    /// 解析 HELLO;格式/版本不符 → nil。
    init?(keys: PairingKeys, hello frame: Data, nonceH: Data = Handshake.randomNonce()) {
        let f = Data(frame)
        guard f.count == 2 + Handshake.nonceLength,
              f[0] == WireType.hello.rawValue, f[1] == Handshake.version else { return nil }
        self.keys = keys
        self.nonceC = f.subdata(in: 2..<f.count)
        self.nonceH = nonceH
    }

    var challengeMessage: Data {
        var d = Data([WireType.challenge.rawValue])
        d.append(nonceC)
        d.append(nonceH)
        d.append(keys.handshakeMAC("H", nonceC: nonceC, nonceH: nonceH))
        return d
    }

    /// CONFIRM 验过 → 会话;否则 nil(口令不符/伪造)。
    func verifyConfirm(_ frame: Data) -> SecureSession? {
        let f = Data(frame)
        guard f.count == 1 + Handshake.macLength, f[0] == WireType.confirm.rawValue else { return nil }
        let macC = f.subdata(in: 1..<f.count)
        guard keys.verifyHandshakeMAC(macC, "C", nonceC: nonceC, nonceH: nonceH) else { return nil }
        let k = keys.sessionKeys(nonceC: nonceC, nonceH: nonceH)
        return SecureSession(sendKey: k.h2c, receiveKey: k.c2h)
    }
}

/// 已认证会话:ChaCha20-Poly1305,nonce = 4 字节 0 ‖ 8 字节计数器(每方向独立密钥,计数器从 0 起)。
///
/// **线程**:发送可能来自多个线程(编码回调/音频/主线程)。`seal(_:then:)` 在**持锁期间**分配计数器
/// 并调用 `transmit`(NWConnection.send 只是入队、不阻塞)——保证"计数器顺序 == 上链路顺序",
/// 否则接收端会把乱序的较小计数器当重放丢掉。
final class SecureSession {
    static let headerLength = 9      // type(1) + counter(8)
    static let tagLength = 16
    static let overhead = headerLength + tagLength

    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private let sendLock = NSLock()
    private var sendCounter: UInt64 = 0
    private let receiveLock = NSLock()
    /// 下一个可接受的最小计数器(严格递增;中转丢帧导致的跳号允许)。
    private var nextReceiveCounter: UInt64 = 0

    init(sendKey: SymmetricKey, receiveKey: SymmetricKey) {
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }

    /// 加密并在持锁期间交给 `transmit` 发出。加密失败 → 不发(**绝不退回明文**),返回 false。
    @discardableResult
    func seal(_ plaintext: Data, then transmit: (Data) -> Void) -> Bool {
        sendLock.lock(); defer { sendLock.unlock() }
        let header = Self.header(counter: sendCounter)
        guard let box = try? ChaChaPoly.seal(plaintext, using: sendKey,
                                             nonce: Self.nonce(counter: sendCounter), authenticating: header)
        else { return false }
        sendCounter &+= 1
        var frame = header
        frame.append(box.ciphertext)
        frame.append(box.tag)
        transmit(frame)
        return true
    }

    /// 便于测试:加密并直接返回帧。
    func seal(_ plaintext: Data) -> Data? {
        var out: Data?
        seal(plaintext) { out = $0 }
        return out
    }

    /// DATA 帧 → 明文。篡改/截断/错钥/重放(计数器未递增)一律 nil。
    func open(_ frame: Data) -> Data? {
        let f = Data(frame)
        guard f.count >= Self.overhead, f[0] == WireType.data.rawValue else { return nil }
        let counter = f.subdata(in: 1..<Self.headerLength).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        receiveLock.lock(); defer { receiveLock.unlock() }
        guard counter >= nextReceiveCounter else { return nil }
        guard let box = try? ChaChaPoly.SealedBox(
                nonce: Self.nonce(counter: counter),
                ciphertext: f.subdata(in: Self.headerLength..<(f.count - Self.tagLength)),
                tag: f.subdata(in: (f.count - Self.tagLength)..<f.count)),
              let plain = try? ChaChaPoly.open(box, using: receiveKey,
                                               authenticating: f.subdata(in: 0..<Self.headerLength))
        else { return nil }
        nextReceiveCounter = counter &+ 1
        return plain
    }

    private static func header(counter: UInt64) -> Data {
        var d = Data([WireType.data.rawValue])
        withUnsafeBytes(of: counter.bigEndian) { d.append(contentsOf: $0) }
        return d
    }

    private static func nonce(counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { bytes.append(contentsOf: $0) }
        return try! ChaChaPoly.Nonce(data: bytes)   // 恒为 12 字节,不会失败
    }
}
