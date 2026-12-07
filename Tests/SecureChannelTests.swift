import XCTest
@testable import RemoteMac

/// 协议 v2:认证握手 + 会话密钥 + 计数器 nonce。
final class SecureChannelTests: XCTestCase {
    private let secret = "ABCDE-FGHJK-MNPQR-STUVW"

    /// 跑一遍完整握手,返回 (host 会话, client 会话)。
    private func establish(hostSecret: String? = nil, clientSecret: String? = nil) -> (SecureSession, SecureSession)? {
        let ck = PairingKeys(secret: clientSecret ?? secret)
        let hk = PairingKeys(secret: hostSecret ?? secret)
        let client = ClientHandshake(keys: ck)
        guard let host = HostHandshake(keys: hk, hello: client.helloMessage) else { return nil }
        guard case .established(let confirm, let clientSession) = client.handleChallenge(host.challengeMessage),
              let hostSession = host.verifyConfirm(confirm) else { return nil }
        return (hostSession, clientSession)
    }

    // MARK: - 握手

    func test_handshake_succeeds_withSameSecret() {
        XCTAssertNotNil(establish())
    }

    func test_handshake_secretIsCanonicalized() {
        // 大小写/空白/连字符不影响(用户手抄口令)
        XCTAssertNotNil(establish(hostSecret: secret, clientSecret: " abcdefghjk mnpqr-stuvw "))
    }

    /// 口令不符 → Client 验不过 Host 的 MAC,报 wrongSecret,且**不会**发出 CONFIRM(不给冒充 Host 者任何材料)。
    func test_handshake_wrongSecret_detectedByClient() {
        let client = ClientHandshake(keys: PairingKeys(secret: "另一个口令"))
        let host = HostHandshake(keys: PairingKeys(secret: secret), hello: client.helloMessage)!
        guard case .wrongSecret = client.handleChallenge(host.challengeMessage) else {
            return XCTFail("应判定为口令不符")
        }
    }

    /// 不知道口令的 Client 伪造 CONFIRM → Host 拒绝(不会成为活动会话)。
    func test_handshake_forgedConfirm_rejectedByHost() {
        let hk = PairingKeys(secret: secret)
        let attacker = ClientHandshake(keys: PairingKeys(secret: "guess"))
        let host = HostHandshake(keys: hk, hello: attacker.helloMessage)!
        var forged = Data([WireType.confirm.rawValue])
        forged.append(Data(repeating: 0xAB, count: Handshake.macLength))
        XCTAssertNil(host.verifyConfirm(forged))
        // 用错口令算出的"真"CONFIRM 也不行(attacker 自己会判 wrongSecret,这里直接构造另一轮)
        let otherHost = HostHandshake(keys: PairingKeys(secret: "guess"), hello: attacker.helloMessage)!
        guard case .established(let confirm, _) = attacker.handleChallenge(otherHost.challengeMessage) else {
            return XCTFail()
        }
        XCTAssertNil(host.verifyConfirm(confirm))
    }

    /// 录下的旧 CONFIRM 不能用于新一轮握手(Host 每轮新 nonceH)。
    func test_handshake_replayedConfirm_rejected() {
        let keys = PairingKeys(secret: secret)
        let client = ClientHandshake(keys: keys)
        let round1 = HostHandshake(keys: keys, hello: client.helloMessage)!
        guard case .established(let confirm1, _) = client.handleChallenge(round1.challengeMessage) else { return XCTFail() }
        let round2 = HostHandshake(keys: keys, hello: client.helloMessage)!   // 攻击者重放同一个 HELLO
        XCTAssertNil(round2.verifyConfirm(confirm1))
    }

    /// Client 重试换了 nonce 后,迟到的旧 CHALLENGE 只是"过期",不能被当成口令错误(否则正确口令也会被拒)。
    func test_handshake_staleChallenge_isNotWrongSecret() {
        let keys = PairingKeys(secret: secret)
        let attempt1 = ClientHandshake(keys: keys)
        let attempt2 = ClientHandshake(keys: keys)   // 3s 未回应 → 重试
        let reply1 = HostHandshake(keys: keys, hello: attempt1.helloMessage)!
        guard case .stale = attempt2.handleChallenge(reply1.challengeMessage) else { return XCTFail("应判为过期") }
        let reply2 = HostHandshake(keys: keys, hello: attempt2.helloMessage)!
        guard case .established(let confirm, _) = attempt2.handleChallenge(reply2.challengeMessage) else { return XCTFail() }
        XCTAssertNotNil(reply2.verifyConfirm(confirm))
    }

    func test_handshake_malformedMessages() {
        let keys = PairingKeys(secret: secret)
        XCTAssertNil(HostHandshake(keys: keys, hello: Data()))
        XCTAssertNil(HostHandshake(keys: keys, hello: Data([WireType.hello.rawValue, 1] + [UInt8](repeating: 0, count: 32))))  // 旧版本号
        XCTAssertNil(HostHandshake(keys: keys, hello: Data([WireType.hello.rawValue, Handshake.version, 0])))                  // 截断
        let client = ClientHandshake(keys: keys)
        guard case .malformed = client.handleChallenge(Data([WireType.challenge.rawValue, 1, 2])) else { return XCTFail() }
        let host = HostHandshake(keys: keys, hello: client.helloMessage)!
        XCTAssertNil(host.verifyConfirm(Data([WireType.confirm.rawValue])))
    }

    // MARK: - 会话数据

    func test_session_roundTrip_bothDirections() {
        let (host, client) = establish()!
        let video = Data("被控机 → 控制端 的一帧视频载荷".utf8)
        XCTAssertEqual(client.open(host.seal(video)!), video)
        let input = InputEvent.key(keyCode: 55, down: true, modifiers: 0).encode()
        XCTAssertEqual(host.open(client.seal(input)!), input)
        XCTAssertEqual(client.open(host.seal(Data())!), Data())   // 空载荷合法
    }

    func test_session_overheadAndType() {
        let (host, _) = establish()!
        let sealed = host.seal(Data([1, 2, 3]))!
        XCTAssertEqual(sealed.count, 3 + SecureSession.overhead)
        XCTAssertEqual(Handshake.type(of: sealed), .data)
    }

    /// 同会话内重放/回退的帧被拒(计数器必须递增)。
    func test_session_replayRejected() {
        let (host, client) = establish()!
        let f0 = host.seal(Data("a".utf8))!
        let f1 = host.seal(Data("b".utf8))!
        XCTAssertNotNil(client.open(f0))
        XCTAssertNotNil(client.open(f1))
        XCTAssertNil(client.open(f0))   // 回放旧帧
        XCTAssertNil(client.open(f1))   // 重复帧
    }

    /// 中转丢帧 = 计数器跳号:允许。
    func test_session_gapsAllowed() {
        let (host, client) = establish()!
        _ = host.seal(Data("dropped-1".utf8))
        _ = host.seal(Data("dropped-2".utf8))
        let f2 = host.seal(Data("c".utf8))!
        XCTAssertEqual(client.open(f2), Data("c".utf8))
    }

    /// 上一次会话录下的帧在新会话里开不了(每次会话密钥不同)。
    func test_session_crossSessionReplayRejected() {
        let (oldHost, _) = establish()!
        let recorded = oldHost.seal(Data("旧会话的帧".utf8))!
        let (_, newClient) = establish()!
        XCTAssertNil(newClient.open(recorded))
    }

    /// 反射:Host 发的帧回灌给 Host 自己 → 方向分钥,开不了。
    func test_session_reflectionRejected() {
        let (host, client) = establish()!
        XCTAssertNil(host.open(host.seal(Data("视频帧".utf8))!))
        XCTAssertNil(client.open(client.seal(Data("输入".utf8))!))
    }

    func test_session_tamperedOrTruncated_rejected() {
        let (host, client) = establish()!
        var sealed = host.seal(Data("机密内容".utf8))!
        sealed[sealed.count / 2] ^= 0xFF
        XCTAssertNil(client.open(sealed))
        var counterBumped = host.seal(Data("x".utf8))!
        counterBumped[8] ^= 0x01            // 改计数器(在 AAD 里)→ 认证失败
        XCTAssertNil(client.open(counterBumped))
        XCTAssertNil(client.open(Data([WireType.data.rawValue, 0, 0])))
        XCTAssertNil(client.open(Data()))
    }

    /// 多线程并发发送:计数器顺序 == 交付顺序,接收端一帧不丢(seal 持锁期间入队)。
    func test_session_concurrentSendsStayOrdered() {
        let (host, client) = establish()!
        let lock = NSLock()
        var wire: [Data] = []
        DispatchQueue.concurrentPerform(iterations: 400) { i in
            host.seal(Data("\(i)".utf8)) { frame in lock.lock(); wire.append(frame); lock.unlock() }
        }
        XCTAssertEqual(wire.count, 400)
        XCTAssertEqual(wire.compactMap { client.open($0) }.count, 400)
    }

    // MARK: - 与分帧器联调

    func test_wireRoundTrip_throughStreamFramer() {
        let (host, client) = establish()!
        let packet = VideoFramePacket(pts: 42, isKeyframe: true, parameterSets: [Data([1, 2])], nalData: Data([9, 9, 9]))
        var stream = Data()
        stream.append(StreamFramer.frame(host.seal(packet.encode())!))
        stream.append(StreamFramer.frame(host.seal(Data("second".utf8))!))
        var framer = StreamFramer()
        let frames = framer.append(stream)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(VideoFramePacket.decode(client.open(frames[0])!), packet)
        XCTAssertEqual(client.open(frames[1]), Data("second".utf8))
    }

    // MARK: - 中转房间令牌

    func test_relayToken_deterministicAndBound() {
        let a = PairingKeys(secret: secret)
        XCTAssertEqual(a.relayToken(room: "ABC234"), PairingKeys(secret: secret.lowercased()).relayToken(room: "ABC234"))
        XCTAssertNotEqual(a.relayToken(room: "ABC234"), a.relayToken(room: "ABC235"))
        XCTAssertNotEqual(a.relayToken(room: "ABC234"), PairingKeys(secret: "other").relayToken(room: "ABC234"))
        let token = a.relayToken(room: "ABC234")
        XCTAssertEqual(token.count, 32)
        XCTAssertTrue(token.allSatisfy { "0123456789abcdef".contains($0) })   // remotemac-relay.py TOKEN_RE
    }

    func test_relayHandshakeLine_format() {
        let line = RelayConfig(host: "h", port: 1, room: "ABC234").handshake(role: "HOST", keys: PairingKeys(secret: secret))
        let parts = String(decoding: line, as: UTF8.self).split(separator: " ")
        XCTAssertEqual(parts.count, 4)
        XCTAssertEqual(parts[0], "ZKRELAY")
        XCTAssertTrue(String(decoding: line, as: UTF8.self).hasSuffix("\n"))
    }
}
