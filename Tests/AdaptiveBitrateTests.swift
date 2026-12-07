import XCTest
@testable import RemoteMac

final class AdaptiveBitrateTests: XCTestCase {
    func test_congestion_dropsBitrate() {
        var c = AdaptiveBitrateController(start: 8_000_000, floor: 2_000_000, ceiling: 8_000_000)
        let after = c.update(deliveryRatio: 0.5)   // half the frames arrived → congestion
        XCTAssertEqual(after, 6_000_000)            // 8M*0.75
        XCTAssertLessThan(c.update(deliveryRatio: 0.4), 6_000_000)
    }

    func test_floor_clamped() {
        var c = AdaptiveBitrateController(start: 3_000_000, floor: 2_000_000, ceiling: 8_000_000)
        for _ in 0..<20 { c.update(deliveryRatio: 0.0) }
        XCTAssertEqual(c.bitrate, 2_000_000, "should not drop below the floor")
    }

    func test_protective_default_noUpwardProbing() {
        // ceiling == start → protective: never exceeds the starting bitrate even when the link is clear.
        var c = AdaptiveBitrateController(start: 7_000_000, floor: 2_000_000, ceiling: 7_000_000)
        for _ in 0..<20 { c.update(deliveryRatio: 1.0) }
        XCTAssertEqual(c.bitrate, 7_000_000)
    }

    func test_healthy_raisesWhenCeilingHigher_afterStreak() {
        var c = AdaptiveBitrateController(start: 7_000_000, floor: 2_000_000, ceiling: 12_000_000)
        // Needs raiseStreak (3) consecutive healthy updates to step up
        XCTAssertEqual(c.update(deliveryRatio: 1.0), 7_000_000)
        XCTAssertEqual(c.update(deliveryRatio: 1.0), 7_000_000)
        XCTAssertEqual(c.update(deliveryRatio: 1.0), 8_000_000)  // 3rd → +1M
    }

    func test_recoversToCeiling_thenStops() {
        var c = AdaptiveBitrateController(start: 5_000_000, floor: 2_000_000, ceiling: 6_000_000)
        for _ in 0..<30 { c.update(deliveryRatio: 1.0) }
        XCTAssertEqual(c.bitrate, 6_000_000, "stops once it reaches the ceiling")
    }

    func test_middleBand_holds() {
        var c = AdaptiveBitrateController(start: 7_000_000, floor: 2_000_000, ceiling: 12_000_000)
        for _ in 0..<10 { c.update(deliveryRatio: 0.90) }   // 0.85..0.95 middle band
        XCTAssertEqual(c.bitrate, 7_000_000)
    }

    func test_feedbackMessage_roundTrip() {
        for fps in [0.0, 30.0, 59.6, 60.0, 120.0] {
            let decoded = FeedbackMessage.decode(FeedbackMessage.encode(fps: fps))
            XCTAssertEqual(decoded, fps.rounded())
        }
        XCTAssertNil(FeedbackMessage.decode(Data([0x01, 0x02])))
        XCTAssertNil(FeedbackMessage.decode(ClipboardMessage.encode("x")))
    }
}
