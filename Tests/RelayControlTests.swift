import XCTest
@testable import RemoteMac

final class RelayControlTests: XCTestCase {
    func test_presence_roundTrip() {
        XCTAssertEqual(RelayControl.decodePresence(RelayControl.encodePresence(true)), true)
        XCTAssertEqual(RelayControl.decodePresence(RelayControl.encodePresence(false)), false)
        XCTAssertEqual(RelayControl.encodePresence(true).count, 5)
    }

    func test_decode_rejectsWrongLengthOrMagic() {
        XCTAssertNil(RelayControl.decodePresence(Data([0x5A, 0x4B, 0x52, 0x4C])))            // 4 字节(缺 flag)
        XCTAssertNil(RelayControl.decodePresence(Data([0x5A, 0x4B, 0x52, 0x4C, 1, 2])))      // 6 字节
        XCTAssertNil(RelayControl.decodePresence(Data([0x01, 0x02, 0x03, 0x04, 0x01])))      // 5 字节但非 ZKRL
    }

    func test_reject_roundTrip() {
        let f = RelayControl.encodeReject(.tokenMismatch)
        XCTAssertEqual(f.count, 5)
        XCTAssertEqual(RelayControl.decodeReject(f), .tokenMismatch)
        XCTAssertNil(RelayControl.decodePresence(f))
        XCTAssertNil(RelayControl.decodeReject(RelayControl.encodePresence(true)))
        XCTAssertEqual(RelayControl.decodeReject(Data([0x5A, 0x4B, 0x52, 0x58, 99])), .tokenMismatch)  // 未知原因也算拒绝
    }

    /// 与 remotemac-relay.py 线格式一致:长度 5 + b'ZKRX' + reason。
    func test_reject_matchesRelayWireFormat() {
        var framer = StreamFramer()
        let frames = framer.append(Data([0, 0, 0, 5, 0x5A, 0x4B, 0x52, 0x58, 1]))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(RelayControl.decodeReject(frames[0]), .tokenMismatch)
    }

    /// 与其它消息不撞:1 字符剪贴板 ZKC1 虽 5 字节但 magic 不同;端到端帧首字节是 WireType(非 'Z')。
    func test_notConfusedWithClipboardOrEncrypted() {
        let oneCharClip = ClipboardMessage.encode("x")   // ZKC1 + 1 字节 = 5 字节
        XCTAssertEqual(oneCharClip.count, 5)
        XCTAssertNil(RelayControl.decodePresence(oneCharClip))
        XCTAssertNil(RelayControl.decodeReject(oneCharClip))
        let hello = ClientHandshake(keys: PairingKeys(secret: "k")).helloMessage
        XCTAssertNil(RelayControl.decodePresence(hello))
        XCTAssertNil(Handshake.type(of: RelayControl.encodePresence(true)))   // 中转帧不会被当成协议帧
    }
}
