import XCTest
@testable import RemoteMac

final class RelayControlTests: XCTestCase {
    func test_presence_roundTrip() {
        XCTAssertEqual(RelayControl.decodePresence(RelayControl.encodePresence(true)), true)
        XCTAssertEqual(RelayControl.decodePresence(RelayControl.encodePresence(false)), false)
        XCTAssertEqual(RelayControl.encodePresence(true).count, 5)
    }

    func test_decode_rejectsWrongLengthOrMagic() {
        XCTAssertNil(RelayControl.decodePresence(Data([0x5A, 0x4B, 0x52, 0x4C])))            // 4 bytes (flag missing)
        XCTAssertNil(RelayControl.decodePresence(Data([0x5A, 0x4B, 0x52, 0x4C, 1, 2])))      // 6 bytes
        XCTAssertNil(RelayControl.decodePresence(Data([0x01, 0x02, 0x03, 0x04, 0x01])))      // 5 bytes but not ZKRL
    }

    func test_reject_roundTrip() {
        let f = RelayControl.encodeReject(.tokenMismatch)
        XCTAssertEqual(f.count, 5)
        XCTAssertEqual(RelayControl.decodeReject(f), .tokenMismatch)
        XCTAssertNil(RelayControl.decodePresence(f))
        XCTAssertNil(RelayControl.decodeReject(RelayControl.encodePresence(true)))
        XCTAssertEqual(RelayControl.decodeReject(Data([0x5A, 0x4B, 0x52, 0x58, 99])), .tokenMismatch)  // an unknown reason also counts as a rejection
    }

    /// Matches the remotemac-relay.py wire format: length 5 + b'ZKRX' + reason.
    func test_reject_matchesRelayWireFormat() {
        var framer = StreamFramer()
        let frames = framer.append(Data([0, 0, 0, 5, 0x5A, 0x4B, 0x52, 0x58, 1]))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(RelayControl.decodeReject(frames[0]), .tokenMismatch)
    }

    /// Doesn't collide with other messages: a 1-char clipboard ZKC1 is also 5 bytes but has a different magic; an end-to-end frame's first byte is a WireType (not 'Z').
    func test_notConfusedWithClipboardOrEncrypted() {
        let oneCharClip = ClipboardMessage.encode("x")   // ZKC1 + 1 byte = 5 bytes
        XCTAssertEqual(oneCharClip.count, 5)
        XCTAssertNil(RelayControl.decodePresence(oneCharClip))
        XCTAssertNil(RelayControl.decodeReject(oneCharClip))
        let hello = ClientHandshake(keys: PairingKeys(secret: "k")).helloMessage
        XCTAssertNil(RelayControl.decodePresence(hello))
        XCTAssertNil(Handshake.type(of: RelayControl.encodePresence(true)))   // relay frames are never mistaken for protocol frames
    }
}
