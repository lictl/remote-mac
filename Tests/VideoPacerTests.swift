import XCTest
@testable import RemoteMac

final class VideoPacerTests: XCTestCase {
    private var clock: TimeInterval = 100
    private func pacer() -> VideoPacer { VideoPacer(slack: 0.03, initialLimit: 0.15, baselineWindow: 10, now: { [unowned self] in self.clock }) }

    func test_frameAck_roundTrip() {
        XCTAssertEqual(FrameAck.decode(FrameAck.encode(pts: 123_456_789)), 123_456_789)
        XCTAssertEqual(FrameAck.decode(FrameAck.encode(pts: -1)), -1)
        XCTAssertNil(FrameAck.decode(Data(FrameAck.magic)))
        XCTAssertNil(FrameAck.decode(FeedbackMessage.encode(fps: 60)))
        XCTAssertNil(InputEvent.decode(FrameAck.encode(pts: 1)))   // not confused with other reverse-channel messages
    }

    func test_noCongestion_whenAcksReturnQuickly() {
        let p = pacer()
        for i in 0..<10 {
            p.didSend(pts: Int64(i)); clock += 0.01; p.didAck(pts: Int64(i)); clock += 0.006
            XCTAssertFalse(p.shouldSkip())
        }
        XCTAssertEqual(p.stats().inFlight, 0)
        XCTAssertEqual(p.stats().minRTT!, 0.01, accuracy: 1e-9)
    }

    func test_skipsWhenOldestFrameWaitsBeyondBaselinePlusSlack() {
        let p = pacer()
        p.didSend(pts: 1); clock += 0.01; p.didAck(pts: 1)          // baseline 10ms
        p.didSend(pts: 2); clock += 0.03
        XCTAssertFalse(p.shouldSkip())                                // 30ms < 10+30
        clock += 0.02
        XCTAssertTrue(p.shouldSkip())                                 // 50ms > 40ms → queuing
        XCTAssertTrue(p.didAck(pts: 2))                               // recovered + frames were skipped → resend
        XCTAssertFalse(p.shouldSkip())
        XCTAssertEqual(p.stats().skipped, 1)
    }

    /// Frames dropped by the relay never get an ack, but a later frame's ack dequeues them along with it.
    func test_droppedFramesClearedByLaterAck() {
        let p = pacer()
        for i in 1...5 { p.didSend(pts: Int64(i)); clock += 0.016 }
        p.didAck(pts: 5)
        XCTAssertEqual(p.stats().inFlight, 0)
        XCTAssertFalse(p.shouldSkip())
    }

    func test_initialLimitBeforeFirstAck() {
        let p = pacer()
        p.didSend(pts: 1); clock += 0.1
        XCTAssertFalse(p.shouldSkip())
        clock += 0.1
        XCTAssertTrue(p.shouldSkip())
    }

    /// Peer never acks (old version) → pacing is disabled after 2s, so it can't skip frames forever and freeze the picture; it resumes once acks arrive.
    func test_disablesWhenPeerNeverAcks() {
        let p = pacer()
        p.didSend(pts: 1); clock += 0.5
        XCTAssertTrue(p.shouldSkip())
        clock += 2
        XCTAssertFalse(p.shouldSkip())
        p.didSend(pts: 2); clock += 0.01
        XCTAssertFalse(p.shouldSkip())     // disabled
        p.didAck(pts: 2)                   // an ack appears (baseline 10ms) → resumes
        p.didSend(pts: 3); clock += 0.5
        XCTAssertTrue(p.shouldSkip())
    }

    func test_unknownAckIgnored_andResetClears() {
        let p = pacer()
        p.didSend(pts: 1)
        XCTAssertFalse(p.didAck(pts: 999))
        XCTAssertEqual(p.stats().inFlight, 1)
        p.reset()
        XCTAssertEqual(p.stats().inFlight, 0)
        XCTAssertNil(p.stats().minRTT)
    }

    func test_baselineAdaptsAfterWindow() {
        let p = pacer()
        p.didSend(pts: 1); clock += 0.005; p.didAck(pts: 1)          // 5ms (old link)
        clock += 11
        p.didSend(pts: 2); clock += 0.05; p.didAck(pts: 2)           // window rolls: baseline becomes this window's minimum
        clock += 11
        p.didSend(pts: 3); clock += 0.05; p.didAck(pts: 3)
        XCTAssertEqual(p.stats().minRTT!, 0.05, accuracy: 1e-9)
    }
}
