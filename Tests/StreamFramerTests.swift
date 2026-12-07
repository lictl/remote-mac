import XCTest
@testable import RemoteMac

final class StreamFramerTests: XCTestCase {
    func test_singleMessageAcrossTwoChunks() {
        let payload = Data([10, 20, 30, 40, 50])
        let framed = StreamFramer.frame(payload)
        var framer = StreamFramer()
        let a = framer.append(framed.prefix(3))       // less than one frame
        XCTAssertTrue(a.isEmpty)
        let b = framer.append(framed.suffix(from: 3)) // completes it
        XCTAssertEqual(b, [payload])
    }

    func test_twoMessagesInOneChunk() {
        let p1 = Data([1, 2]); let p2 = Data([3, 4, 5])
        var chunk = StreamFramer.frame(p1); chunk.append(StreamFramer.frame(p2))
        var framer = StreamFramer()
        XCTAssertEqual(framer.append(chunk), [p1, p2])
    }

    func test_emptyPayloadRoundTrips() {
        var framer = StreamFramer()
        XCTAssertEqual(framer.append(StreamFramer.frame(Data())), [Data()])
    }

    /// Frame length over the cap (e.g. a malicious/corrupt 0xFFFFFFFF prefix) → marked poisoned, no bytes hoarded, all later input dropped.
    func test_oversizedLengthPoisonsFramer() {
        var framer = StreamFramer()
        var header = Data()
        let huge = UInt32(StreamFramer.maxFrameLength + 1).bigEndian
        withUnsafeBytes(of: huge) { header.append(contentsOf: $0) }
        XCTAssertEqual(framer.append(header), [])
        XCTAssertTrue(framer.poisoned)
        // Once poisoned, even valid frames are no longer decoded (the stream can't be realigned; the caller should disconnect and reconnect).
        XCTAssertEqual(framer.append(StreamFramer.frame(Data([1, 2, 3]))), [])
    }

    /// Complete frames cut before poisoning are still returned (data before the corruption point is valid).
    func test_framesBeforePoisonStillDelivered() {
        let good = Data([9, 9])
        var chunk = StreamFramer.frame(good)
        let huge = UInt32(StreamFramer.maxFrameLength + 1).bigEndian
        withUnsafeBytes(of: huge) { chunk.append(contentsOf: $0) }
        var framer = StreamFramer()
        XCTAssertEqual(framer.append(chunk), [good])
        XCTAssertTrue(framer.poisoned)
    }

    /// A frame length exactly equal to the cap is valid (just waits for bytes, not poisoned).
    func test_maxLengthHeaderIsNotPoisoned() {
        var framer = StreamFramer()
        var header = Data()
        let max = UInt32(StreamFramer.maxFrameLength).bigEndian
        withUnsafeBytes(of: max) { header.append(contentsOf: $0) }
        XCTAssertEqual(framer.append(header), [])
        XCTAssertFalse(framer.poisoned)
    }
}
