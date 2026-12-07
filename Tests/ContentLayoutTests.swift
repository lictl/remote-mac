import XCTest
import CoreGraphics
@testable import RemoteMac

final class ContentLayoutTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 1000, height: 500)

    // MARK: - letterbox(fillHeight=false)

    func test_letterbox_widerThanWindow_fitsWidthBlackTopBottom() {
        // 21:9 (2.333, wider than the 2:1 window) → width-limited, black bars top and bottom.
        let r = ContentLayout.rect(videoSize: CGSize(width: 2100, height: 900), bounds: bounds, fillHeight: false, panX: 0)
        XCTAssertEqual(r.width, 1000, accuracy: 0.01)
        XCTAssertEqual(r.height, 1000.0 * 900 / 2100, accuracy: 0.01)  // ~428.6
        XCTAssertEqual(r.minX, 0, accuracy: 0.01)
        XCTAssertEqual(r.midY, bounds.midY, accuracy: 0.01)  // vertically centered
    }

    func test_letterbox_narrowerThanWindow_fitsHeightBlackLeftRight() {
        // 16:9 (1.778, narrower than the 2:1 window) → height-limited, black bars left and right.
        let r = ContentLayout.rect(videoSize: CGSize(width: 1920, height: 1080), bounds: bounds, fillHeight: false, panX: 0)
        XCTAssertEqual(r.height, 500, accuracy: 0.01)
        XCTAssertEqual(r.width, 500.0 * 1920 / 1080, accuracy: 0.01)  // ~888.9
        XCTAssertEqual(r.midX, bounds.midX, accuracy: 0.01)  // horizontally centered
    }

    func test_letterbox_tallerThanWindow_fitsHeightBlackLeftRight() {
        // 1:1 video in a 2:1 window → height-limited, black bars left and right.
        let r = ContentLayout.rect(videoSize: CGSize(width: 1000, height: 1000), bounds: bounds, fillHeight: false, panX: 0)
        XCTAssertEqual(r.height, 500, accuracy: 0.01)
        XCTAssertEqual(r.width, 500, accuracy: 0.01)
        XCTAssertEqual(r.midX, bounds.midX, accuracy: 0.01)  // horizontally centered
    }

    func test_letterbox_matchesAVMakeRectSemantics_centered() {
        let r = ContentLayout.rect(videoSize: CGSize(width: 800, height: 600), bounds: bounds, fillHeight: false, panX: 0)
        // 4:3 in 2:1 → height-limited: h=500, w=666.67, centered.
        XCTAssertEqual(r.height, 500, accuracy: 0.01)
        XCTAssertEqual(r.width, 500.0 * 800 / 600, accuracy: 0.01)
        XCTAssertEqual(r.midX, bounds.midX, accuracy: 0.01)
        XCTAssertEqual(r.midY, bounds.midY, accuracy: 0.01)
    }

    // MARK: - Fill height (fillHeight=true)

    func test_fillHeight_wideContent_overflowsWidth_fullHeight() {
        // 21:9 ultrawide in a 2:1 window → full height (500), width = 500*21/9 ~ 1166.7 > 1000 → overflows.
        let v = CGSize(width: 2100, height: 900)
        let r = ContentLayout.rect(videoSize: v, bounds: bounds, fillHeight: true, panX: 0)
        XCTAssertEqual(r.height, 500, accuracy: 0.01)
        XCTAssertEqual(r.width, 500.0 * 2100 / 900, accuracy: 0.01)
        XCTAssertEqual(r.minX, 0, accuracy: 0.01)  // panX=0 → left-aligned
    }

    func test_fillHeight_panClampedToMax() {
        let v = CGSize(width: 2100, height: 900)
        let maxPan = ContentLayout.maxPanX(videoSize: v, bounds: bounds, fillHeight: true)
        XCTAssertEqual(maxPan, 500.0 * 2100 / 900 - 1000, accuracy: 0.01)  // ~166.7
        // Pan halfway
        let rHalf = ContentLayout.rect(videoSize: v, bounds: bounds, fillHeight: true, panX: maxPan / 2)
        XCTAssertEqual(rHalf.minX, -maxPan / 2, accuracy: 0.01)
        // Beyond max is clamped
        let rOver = ContentLayout.rect(videoSize: v, bounds: bounds, fillHeight: true, panX: maxPan + 999)
        XCTAssertEqual(rOver.minX, -maxPan, accuracy: 0.01)
        // Negative panX is clamped to 0
        let rNeg = ContentLayout.rect(videoSize: v, bounds: bounds, fillHeight: true, panX: -50)
        XCTAssertEqual(rNeg.minX, 0, accuracy: 0.01)
    }

    func test_fillHeight_narrowContent_centeredNoPan() {
        // Tall, narrow content (narrower than the window after filling height) → centered, maxPan=0.
        let v = CGSize(width: 600, height: 900)  // fill height 500 → width 333.3 < 1000
        let r = ContentLayout.rect(videoSize: v, bounds: bounds, fillHeight: true, panX: 0)
        XCTAssertEqual(r.height, 500, accuracy: 0.01)
        XCTAssertEqual(r.midX, bounds.midX, accuracy: 0.01)
        XCTAssertEqual(ContentLayout.maxPanX(videoSize: v, bounds: bounds, fillHeight: true), 0, accuracy: 0.01)
    }

    // MARK: - Normalization (forward transform + inverse)

    func test_normalize_corners_letterbox() {
        let v = CGSize(width: 1000, height: 500)  // same aspect as the window → content fills bounds
        let r = ContentLayout.rect(videoSize: v, bounds: bounds, fillHeight: false, panX: 0)
        // Top-left corner (view top-left = largest y) → (0,0)
        let tl = ContentLayout.normalize(point: CGPoint(x: r.minX, y: r.maxY), content: r)
        XCTAssertEqual(tl!.nx, 0, accuracy: 1e-9)
        XCTAssertEqual(tl!.ny, 0, accuracy: 1e-9)
        // Bottom-right corner (view bottom-right = smallest y) → (1,1)
        let br = ContentLayout.normalize(point: CGPoint(x: r.maxX, y: r.minY), content: r)
        XCTAssertEqual(br!.nx, 1, accuracy: 1e-9)
        XCTAssertEqual(br!.ny, 1, accuracy: 1e-9)
        // Center → (0.5,0.5)
        let c = ContentLayout.normalize(point: CGPoint(x: r.midX, y: r.midY), content: r)
        XCTAssertEqual(c!.nx, 0.5, accuracy: 1e-9)
        XCTAssertEqual(c!.ny, 0.5, accuracy: 1e-9)
    }

    func test_normalize_yIsFlipped_topOfViewMapsToNyZero() {
        let v = CGSize(width: 1000, height: 500)
        let r = ContentLayout.rect(videoSize: v, bounds: bounds, fillHeight: false, panX: 0)
        // The top of the view (large y) should map to ny ~ 0 (top of the remote screen).
        let top = ContentLayout.normalize(point: CGPoint(x: r.midX, y: r.maxY - 1), content: r)!
        let bottom = ContentLayout.normalize(point: CGPoint(x: r.midX, y: r.minY + 1), content: r)!
        XCTAssertLessThan(top.ny, 0.01)
        XCTAssertGreaterThan(bottom.ny, 0.99)
    }

    func test_normalize_outsideContent_returnsNil() {
        let v = CGSize(width: 1000, height: 1000)  // black bars left and right
        let r = ContentLayout.rect(videoSize: v, bounds: bounds, fillHeight: false, panX: 0)  // centered, 500 wide
        // Point inside the left black bar (x < content.minX) → nil
        XCTAssertNil(ContentLayout.normalize(point: CGPoint(x: r.minX - 5, y: r.midY), content: r))
        // Point inside the content → non-nil
        XCTAssertNotNil(ContentLayout.normalize(point: CGPoint(x: r.midX, y: r.midY), content: r))
    }

    /// Click mapping after panning: the same screen point with a different panX → a different nx (the content scrolled underneath), and still inverts correctly.
    func test_normalize_underPan_mapsToShiftedContent() {
        let v = CGSize(width: 2100, height: 900)
        let maxPan = ContentLayout.maxPanX(videoSize: v, bounds: bounds, fillHeight: true)
        let screenPoint = CGPoint(x: 500, y: 250)  // window center

        let r0 = ContentLayout.rect(videoSize: v, bounds: bounds, fillHeight: true, panX: 0)
        let n0 = ContentLayout.normalize(point: screenPoint, content: r0)!
        let rMax = ContentLayout.rect(videoSize: v, bounds: bounds, fillHeight: true, panX: maxPan)
        let nMax = ContentLayout.normalize(point: screenPoint, content: rMax)!

        XCTAssertGreaterThan(nMax.nx, n0.nx, "after panning the content, the same screen point should map to a remote coordinate further right")
        // Inverse check: nx should equal (screenX - content.minX)/width
        XCTAssertEqual(n0.nx, Double((screenPoint.x - r0.minX) / r0.width), accuracy: 1e-9)
        XCTAssertEqual(nMax.nx, Double((screenPoint.x - rMax.minX) / rMax.width), accuracy: 1e-9)
    }

    // MARK: - Degenerate input

    func test_zeroVideoSize_returnsEmptyRectAndNoCrash() {
        let r = ContentLayout.rect(videoSize: .zero, bounds: bounds, fillHeight: true, panX: 10)
        XCTAssertEqual(r, .zero)
        XCTAssertNil(ContentLayout.normalize(point: CGPoint(x: 1, y: 1), content: .zero))
        XCTAssertEqual(ContentLayout.maxPanX(videoSize: .zero, bounds: bounds, fillHeight: true), 0)
    }
}
