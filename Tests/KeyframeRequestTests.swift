import XCTest
@testable import RemoteMac

final class KeyframeRequestTests: XCTestCase {
    func test_encodeIsExactlyMagic() {
        XCTAssertEqual(KeyframeRequest.encode(), Data([0x5A, 0x4B, 0x4B, 0x52]))
    }

    func test_roundTrip() {
        XCTAssertTrue(KeyframeRequest.isRequest(KeyframeRequest.encode()))
    }

    func test_rejectsWrongMagicAndLength() {
        XCTAssertFalse(KeyframeRequest.isRequest(Data([0x5A, 0x4B, 0x4B, 0x00])))   // wrong magic
        XCTAssertFalse(KeyframeRequest.isRequest(Data([0x5A, 0x4B, 0x4B])))         // too short
        XCTAssertFalse(KeyframeRequest.isRequest(KeyframeRequest.encode() + [0]))   // trailing bytes
        XCTAssertFalse(KeyframeRequest.isRequest(Data()))                           // empty
    }

    /// A slice with a nonzero startIndex is also judged correctly (guards against Data slice index bases).
    func test_sliceWithNonZeroStartIndex() {
        let padded = Data([0xFF]) + KeyframeRequest.encode()
        XCTAssertTrue(KeyframeRequest.isRequest(padded.dropFirst()))
    }
}
