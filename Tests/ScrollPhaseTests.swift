import AppKit
import XCTest
@testable import RemoteMac

final class ScrollPhaseTests: XCTestCase {
    func test_scrollPhaseMapsToCGScrollPhase() {
        XCTAssertEqual(RemoteControlView.cgScrollPhase([]), 0)
        XCTAssertEqual(RemoteControlView.cgScrollPhase(.began), 1)
        XCTAssertEqual(RemoteControlView.cgScrollPhase(.changed), 2)
        XCTAssertEqual(RemoteControlView.cgScrollPhase(.stationary), 2)
        XCTAssertEqual(RemoteControlView.cgScrollPhase(.ended), 4)
        XCTAssertEqual(RemoteControlView.cgScrollPhase(.cancelled), 8)
        XCTAssertEqual(RemoteControlView.cgScrollPhase(.mayBegin), 128)
    }

    func test_momentumPhaseMapsToCGMomentumPhase() {
        XCTAssertEqual(RemoteControlView.cgMomentumPhase([]), 0)
        XCTAssertEqual(RemoteControlView.cgMomentumPhase(.began), 1)
        XCTAssertEqual(RemoteControlView.cgMomentumPhase(.changed), 2)
        XCTAssertEqual(RemoteControlView.cgMomentumPhase(.ended), 3)
        XCTAssertEqual(RemoteControlView.cgMomentumPhase(.cancelled), 3)
    }

    /// 与 CoreGraphics 的常量一致(线格式直接用 CG 语义)。
    func test_wireValuesMatchCoreGraphics() {
        XCTAssertEqual(UInt32(RemoteControlView.cgScrollPhase(.began)), CGScrollPhase.began.rawValue)
        XCTAssertEqual(UInt32(RemoteControlView.cgScrollPhase(.changed)), CGScrollPhase.changed.rawValue)
        XCTAssertEqual(UInt32(RemoteControlView.cgScrollPhase(.ended)), CGScrollPhase.ended.rawValue)
        XCTAssertEqual(UInt32(RemoteControlView.cgScrollPhase(.cancelled)), CGScrollPhase.cancelled.rawValue)
        XCTAssertEqual(UInt32(RemoteControlView.cgScrollPhase(.mayBegin)), CGScrollPhase.mayBegin.rawValue)
        XCTAssertEqual(UInt32(RemoteControlView.cgMomentumPhase(.began)), CGMomentumScrollPhase.begin.rawValue)
        XCTAssertEqual(UInt32(RemoteControlView.cgMomentumPhase(.changed)), CGMomentumScrollPhase.continuous.rawValue)
        XCTAssertEqual(UInt32(RemoteControlView.cgMomentumPhase(.ended)), CGMomentumScrollPhase.end.rawValue)
    }

    /// 注入侧构造出的事件确实是"连续"像素滚动,行增量由系统按像素换算(不是 1 像素 = 1 行)。
    func test_continuousPixelEventShape() {
        let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 40, wheel2: 0, wheel3: 0)!
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: 2)
        XCTAssertEqual(e.getIntegerValueField(.scrollWheelEventIsContinuous), 1)
        XCTAssertEqual(e.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 40)
        XCTAssertLessThan(abs(e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)), 40)
        let ns = NSEvent(cgEvent: e)!
        XCTAssertTrue(ns.hasPreciseScrollingDeltas)
        XCTAssertEqual(ns.scrollingDeltaY, 40, accuracy: 0.5)
    }
}
