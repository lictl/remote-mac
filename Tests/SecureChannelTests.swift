import XCTest
@testable import RemoteMac

/// Protocol v2: authenticated handshake + session keys + counter nonce.
final class SecureChannelTests: XCTestCase {
    private let secret = "ABCDE-FGHJK-MNPQR-STUVW"

    /// Runs a full handshake and returns (host session, client session).
    private func establish(hostSecret: String? = nil, clientSecret: String? = nil) -> (SecureSession, SecureSession)? {
        let ck = PairingKeys(secret: clientSecret ?? secret)
        let hk = PairingKeys(secret: hostSecret ?? secret)
        let client = ClientHandshake(keys: ck)
        guard let host = HostHandshake(keys: hk, hello: client.helloMessage) else { return nil }
        guard case .established(let confirm, let clientSession) = client.handleChallenge(host.challengeMessage),
              let hostSession = host.verifyConfirm(confirm) else { return nil }
        return (hostSession, clientSession)
    }

    // MARK: - Handshake

    func test_handshake_succeeds_withSameSecret() {
        XCTAssertNotNil(establish())
    }

    func test_handshake_secretIsCanonicalized() {
        // Case, whitespace and hyphens don't matter (users copy the passphrase by hand)
        XCTAssertNotNil(establish(hostSecret: secret, clientSecret: " abcdefghjk mnpqr-stuvw "))
    }

    /// Passphrase mismatch → the Client fails to verify the Host's MAC, reports wrongSecret, and does **not** send CONFIRM (giving a Host impersonator nothing).
    func test_handshake_wrongSecret_detectedByClient() {
        let client = ClientHandshake(keys: PairingKeys(secret: "另一个口令"))
        let host = HostHandshake(keys: PairingKeys(secret: secret), hello: client.helloMessage)!
        guard case .wrongSecret = client.handleChallenge(host.challengeMessage) else {
            return XCTFail("should be judged a passphrase mismatch")
        }
    }

    /// A Client that doesn't know the passphrase forges CONFIRM → the Host rejects it (no active session).
    func test_handshake_forgedConfirm_rejectedByHost() {
        let hk = PairingKeys(secret: secret)
        let attacker = ClientHandshake(keys: PairingKeys(secret: "guess"))
        let host = HostHandshake(keys: hk, hello: attacker.helloMessage)!
        var forged = Data([WireType.confirm.rawValue])
        forged.append(Data(repeating: 0xAB, count: Handshake.macLength))
        XCTAssertNil(host.verifyConfirm(forged))
        // A "genuine" CONFIRM computed with the wrong passphrase fails too (the attacker itself would judge wrongSecret, so build a separate round here)
        let otherHost = HostHandshake(keys: PairingKeys(secret: "guess"), hello: attacker.helloMessage)!
        guard case .established(let confirm, _) = attacker.handleChallenge(otherHost.challengeMessage) else {
            return XCTFail()
        }
        XCTAssertNil(host.verifyConfirm(confirm))
    }

    /// A recorded old CONFIRM can't be used in a new handshake (the Host uses a fresh nonceH each round).
    func test_handshake_replayedConfirm_rejected() {
        let keys = PairingKeys(secret: secret)
        let client = ClientHandshake(keys: keys)
        let round1 = HostHandshake(keys: keys, hello: client.helloMessage)!
        guard case .established(let confirm1, _) = client.handleChallenge(round1.challengeMessage) else { return XCTFail() }
        let round2 = HostHandshake(keys: keys, hello: client.helloMessage)!   // attacker replays the same HELLO
        XCTAssertNil(round2.verifyConfirm(confirm1))
    }

    /// After the Client retries with a new nonce, a late old CHALLENGE is merely "stale" and must not count as a wrong passphrase (or the correct passphrase would be rejected too).
    func test_handshake_staleChallenge_isNotWrongSecret() {
        let keys = PairingKeys(secret: secret)
        let attempt1 = ClientHandshake(keys: keys)
        let attempt2 = ClientHandshake(keys: keys)   // no reply in 3s → retry
        let reply1 = HostHandshake(keys: keys, hello: attempt1.helloMessage)!
        guard case .stale = attempt2.handleChallenge(reply1.challengeMessage) else { return XCTFail("should be judged stale") }
        let reply2 = HostHandshake(keys: keys, hello: attempt2.helloMessage)!
        guard case .established(let confirm, _) = attempt2.handleChallenge(reply2.challengeMessage) else { return XCTFail() }
        XCTAssertNotNil(reply2.verifyConfirm(confirm))
    }

    func test_handshake_malformedMessages() {
        let keys = PairingKeys(secret: secret)
        XCTAssertNil(HostHandshake(keys: keys, hello: Data()))
        XCTAssertNil(HostHandshake(keys: keys, hello: Data([WireType.hello.rawValue, 1] + [UInt8](repeating: 0, count: 32))))  // old version number
        XCTAssertNil(HostHandshake(keys: keys, hello: Data([WireType.hello.rawValue, Handshake.version, 0])))                  // truncated
        let client = ClientHandshake(keys: keys)
        guard case .malformed = client.handleChallenge(Data([WireType.challenge.rawValue, 1, 2])) else { return XCTFail() }
        let host = HostHandshake(keys: keys, hello: client.helloMessage)!
        XCTAssertNil(host.verifyConfirm(Data([WireType.confirm.rawValue])))
    }

    // MARK: - Session data

    func test_session_roundTrip_bothDirections() {
        let (host, client) = establish()!
        let video = Data("被控机 → 控制端 的一帧视频载荷".utf8)
        XCTAssertEqual(client.open(host.seal(video)!), video)
        let input = InputEvent.key(keyCode: 55, down: true, modifiers: 0).encode()
        XCTAssertEqual(host.open(client.seal(input)!), input)
        XCTAssertEqual(client.open(host.seal(Data())!), Data())   // empty payload is valid
    }

    func test_session_overheadAndType() {
        let (host, _) = establish()!
        let sealed = host.seal(Data([1, 2, 3]))!
        XCTAssertEqual(sealed.count, 3 + SecureSession.overhead)
        XCTAssertEqual(Handshake.type(of: sealed), .data)
    }

    /// Replayed/rolled-back frames within a session are rejected (the counter must increase).
    func test_session_replayRejected() {
        let (host, client) = establish()!
        let f0 = host.seal(Data("a".utf8))!
        let f1 = host.seal(Data("b".utf8))!
        XCTAssertNotNil(client.open(f0))
        XCTAssertNotNil(client.open(f1))
        XCTAssertNil(client.open(f0))   // replayed old frame
        XCTAssertNil(client.open(f1))   // duplicate frame
    }

    /// Frames dropped by the relay = counter gaps: allowed.
    func test_session_gapsAllowed() {
        let (host, client) = establish()!
        _ = host.seal(Data("dropped-1".utf8))
        _ = host.seal(Data("dropped-2".utf8))
        let f2 = host.seal(Data("c".utf8))!
        XCTAssertEqual(client.open(f2), Data("c".utf8))
    }

    /// Frames recorded in a previous session can't be opened in a new one (each session has different keys).
    func test_session_crossSessionReplayRejected() {
        let (oldHost, _) = establish()!
        let recorded = oldHost.seal(Data("旧会话的帧".utf8))!
        let (_, newClient) = establish()!
        XCTAssertNil(newClient.open(recorded))
    }

    /// Reflection: a frame sent by the Host fed back to the Host → keys are per-direction, so it can't be opened.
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
        counterBumped[8] ^= 0x01            // alter the counter (in the AAD) → authentication fails
        XCTAssertNil(client.open(counterBumped))
        XCTAssertNil(client.open(Data([WireType.data.rawValue, 0, 0])))
        XCTAssertNil(client.open(Data()))
    }

    /// Concurrent sends from many threads: counter order == delivery order, and the receiver loses no frame (enqueued while seal holds the lock).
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

    // MARK: - Integration with the framer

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

    // MARK: - Relay room token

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
