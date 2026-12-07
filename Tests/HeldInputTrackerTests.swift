import XCTest
@testable import RemoteMac

final class HeldInputTrackerTests: XCTestCase {
    func test_releasesHeldKeysAndButtons_modifiersLast() {
        var t = HeldInputTracker()
        t.record(.key(keyCode: 55, down: true, modifiers: 0))   // ⌘ held
        t.record(.key(keyCode: 0, down: true, modifiers: 0))    // A held
        t.record(.mouseButton(button: 0, down: true))           // left-button drag in progress
        XCTAssertEqual(t.releaseAll(), [
            .key(keyCode: 0, down: false, modifiers: 0),
            .key(keyCode: 55, down: false, modifiers: 0),
            .mouseButton(button: 0, down: false),
        ])
        XCTAssertTrue(t.isEmpty)
        XCTAssertEqual(t.releaseAll(), [])   // idempotent
    }

    func test_releasedKeysAreNotReleasedAgain() {
        var t = HeldInputTracker()
        t.record(.key(keyCode: 56, down: true, modifiers: 0))
        t.record(.key(keyCode: 56, down: false, modifiers: 0))
        t.record(.mouseButton(button: 1, down: true))
        t.record(.mouseButton(button: 1, down: false))
        XCTAssertTrue(t.isEmpty)
        XCTAssertEqual(t.releaseAll(), [])
    }

    /// Caps Lock is a toggle state: not tracked, so a synthesized key-up won't flip the user's Caps Lock.
    func test_capsLockIgnored() {
        var t = HeldInputTracker()
        t.record(.key(keyCode: 57, down: true, modifiers: 0))
        XCTAssertTrue(t.isEmpty)
    }

    func test_keyRepeatAndOtherEventsHarmless() {
        var t = HeldInputTracker()
        t.record(.key(keyCode: 12, down: true, modifiers: 0))
        t.record(.key(keyCode: 12, down: true, modifiers: 0))   // auto-repeat
        t.record(.mouseMove(nx: 0.5, ny: 0.5))
        t.record(.switchSpace(left: true))
        XCTAssertEqual(t.releaseAll(), [.key(keyCode: 12, down: false, modifiers: 0)])
    }
}
