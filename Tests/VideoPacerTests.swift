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
        XCTAssertNil(InputEvent.decode(FrameAck.encode(pts: 1)))   // 不与反向通道其它消息混淆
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
        p.didSend(pts: 1); clock += 0.01; p.didAck(pts: 1)          // 基线 10ms
        p.didSend(pts: 2); clock += 0.03
        XCTAssertFalse(p.shouldSkip())                                // 30ms < 10+30
        clock += 0.02
        XCTAssertTrue(p.shouldSkip())                                 // 50ms > 40ms → 排队了
        XCTAssertTrue(p.didAck(pts: 2))                               // 恢复 + 跳过过帧 → 补发
        XCTAssertFalse(p.shouldSkip())
        XCTAssertEqual(p.stats().skipped, 1)
    }

    /// 中转丢帧:被丢的帧永远收不到回执,但后面帧的回执会把它一并出队。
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

    /// 对端从不回执(旧版本)→ 2s 后停用节流,不能永远跳帧冻住画面;收到回执后恢复。
    func test_disablesWhenPeerNeverAcks() {
        let p = pacer()
        p.didSend(pts: 1); clock += 0.5
        XCTAssertTrue(p.shouldSkip())
        clock += 2
        XCTAssertFalse(p.shouldSkip())
        p.didSend(pts: 2); clock += 0.01
        XCTAssertFalse(p.shouldSkip())     // 已停用
        p.didAck(pts: 2)                   // 回执出现(基线 10ms)→ 恢复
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
        p.didSend(pts: 1); clock += 0.005; p.didAck(pts: 1)          // 5ms(旧链路)
        clock += 11
        p.didSend(pts: 2); clock += 0.05; p.didAck(pts: 2)           // 窗口滚动:基线改为本窗最小
        clock += 11
        p.didSend(pts: 3); clock += 0.05; p.didAck(pts: 3)
        XCTAssertEqual(p.stats().minRTT!, 0.05, accuracy: 1e-9)
    }
}
