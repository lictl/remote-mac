import AppKit
import Carbon.HIToolbox // kVK_* modifier virtual key codes

/// Remote-control view: on top of `PreviewView` (which renders the remote picture) it captures local
/// mouse/keyboard input, normalizes coordinates, and emits `InputEvent`s via `onInput`; the owner sends
/// them over the back channel to the host for injection.
///
/// ## Display mode: **aspect-fit to the window** by default (letterbox, `fillHeight = false`)
/// The picture is scaled proportionally to fit entirely in the window (shrunk if too wide or too tall,
/// aspect preserved, black bars in the spare space); the whole remote screen is always visible, no panning.
/// On the first frame the session window is resized to the picture's aspect ratio (ClientController), so
/// the bars are usually small.
/// `REMOTEMAC_FILL_HEIGHT=1` restores the old mode: height fills the window, extra width overflows both
/// sides, and moving the mouse to the left/right edge pans horizontally.
/// The content rect (where we draw) and click normalization (where we click) share the same `ContentLayout`
/// geometry → clicks stay aligned after scaling/panning.
///
/// ## Coordinate normalization (letterbox/pan correction + y flip)
/// The view uses AppKit's default bottom-left origin. `ContentLayout.normalize` maps a view point into the
/// content area [0,1]², with ny=0 at the content's **top** (y already flipped), matching the host's
/// `CGDisplayBounds` (top-left origin). Out-of-bounds points are ignored.
///
/// ## Synthetic cursor (fix for "can't see the mouse" on the host)
/// When movement is injected into the host, the system often doesn't render the cursor → the client can't
/// see the pointer. So we **draw our own cursor** on the picture at the current mouse position (zero
/// latency, always accurate: it is exactly where input lands) and hide the local system cursor (no double
/// cursor). The capture side has showsCursor turned off, so the picture never contains a second system cursor.
final class RemoteControlView: PreviewView {
    /// Called for each captured input event (already normalized).
    var onInput: ((InputEvent) -> Void)?

    private var trackingArea: NSTrackingArea?
    private var lastMousePoint: CGPoint = .zero
    /// Whether the pointer is currently inside the view. Only take over the cursor when inside (so layout/resize with a stale point doesn't wrongly hide the local cursor).
    private var pointerInside = false

    // Horizontal edge panning
    private var panVelocity: CGFloat = 0     // px/sec, sign = direction
    private var panTimer: Timer?
    private static let edgeZone: CGFloat = 64       // width of the edge band that triggers panning (pt)
    private static let maxPanSpeed: CGFloat = 1400  // pan speed at the very edge (px/sec)

    // Synthetic cursor
    private var cursorLayer: CALayer?
    private var localCursorHidden = false

    /// The old "fill height + edge pan" mode (`REMOTEMAC_FILL_HEIGHT=1`); the default is aspect-fit to the window.
    static let fillHeightMode = ProcessInfo.processInfo.environment["REMOTEMAC_FILL_HEIGHT"] == "1"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillHeight = Self.fillHeightMode
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        fillHeight = Self.fillHeightMode
    }

    // MARK: - First responder / tracking area

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Register only once, so repeated viewDidMoveToWindow calls don't addObserver again (duplicate unhide calls would break the hide/unhide count balance).
    private var observerInstalled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        if window == nil {
            // View left the window: always restore the local cursor; never leave the user's cursor hidden.
            setLocalCursor(hidden: false)
            stopPanTimer()
        } else if !observerInstalled {
            observerInstalled = true
            // Restore cursor and panning when the app resigns active. Uses the app-level notification
            // (single-window app: app inactive ≈ window lost focus), registered only once so duplicate
            // registrations can't trigger resetInteractive multiple times.
            NotificationCenter.default.addObserver(self, selector: #selector(resetInteractive),
                name: NSApplication.didResignActiveNotification, object: nil)
        }
    }

    @objc private func resetInteractive() {
        pointerInside = false
        setLocalCursor(hidden: false)
        cursorLayer?.isHidden = true
        stopPanTimer()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        // .mouseMoved receives moves without buttons; .mouseEnteredAndExited handles cursor hiding/pan reset;
        // .inVisibleRect follows bounds; .activeAlways tracks whether or not the app is frontmost (during
        // remote control the local app isn't necessarily frontmost).
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        // After a window resize the content rect is recomputed; reposition the synthetic cursor to the current mouse point.
        updateCursor(at: lastMousePoint)
    }

    // MARK: - Content rect / normalization

    private func contentRect() -> CGRect {
        ContentLayout.rect(videoSize: videoSize, bounds: bounds, fillHeight: fillHeight, panX: panX)
    }

    /// Sends a normalized move for the given point (nothing if out of bounds).
    private func emit(at p: CGPoint) {
        guard let (nx, ny) = ContentLayout.normalize(point: p, content: contentRect()) else { return }
        onInput?(.mouseMove(nx: nx, ny: ny))
    }

    // MARK: - Mouse move / drag

    override func mouseMoved(with event: NSEvent) { handleMove(event) }
    override func mouseDragged(with event: NSEvent) { handleMove(event) }
    override func rightMouseDragged(with event: NSEvent) { handleMove(event) }

    private func handleMove(_ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        lastMousePoint = p
        pointerInside = true
        emit(at: p)
        updateCursor(at: p)
        updateEdgePan(at: p)
    }

    // MARK: - Mouse buttons

    override func mouseDown(with event: NSEvent) {
        handleMove(event)   // move the host cursor to the click point first (button events carry no coordinates; they reuse the last move)
        onInput?(.mouseButton(button: 0, down: true))
    }
    override func mouseUp(with event: NSEvent) {
        handleMove(event)
        onInput?(.mouseButton(button: 0, down: false))
    }
    override func rightMouseDown(with event: NSEvent) {
        handleMove(event)
        onInput?(.mouseButton(button: 1, down: true))
    }
    override func rightMouseUp(with event: NSEvent) {
        handleMove(event)
        onInput?(.mouseButton(button: 1, down: false))
    }

    override func mouseEntered(with event: NSEvent) { handleMove(event) }
    override func mouseExited(with event: NSEvent) {
        pointerInside = false
        setLocalCursor(hidden: false)   // left the view: restore the local cursor
        cursorLayer?.isHidden = true
        setPanVelocity(0)               // stop edge panning
    }

    // MARK: - Scrolling

    /// Forwards the scroll deltas the local system already computed, plus gesture phases, unchanged.
    /// Trackpad: pixel deltas (already accelerated locally) + phase/momentum, which the host uses to inject
    /// "continuous" scroll events without accelerating again. Mouse wheel: forwarded as lines.
    override func scrollWheel(with event: NSEvent) {
        onInput?(.scroll(dx: Double(event.scrollingDeltaX), dy: Double(event.scrollingDeltaY),
                         precise: event.hasPreciseScrollingDeltas,
                         phase: Self.cgScrollPhase(event.phase),
                         momentum: Self.cgMomentumPhase(event.momentumPhase)))
    }

    /// NSEvent.Phase → CGScrollPhase (began 1 / changed 2 / ended 4 / cancelled 8 / mayBegin 128).
    static func cgScrollPhase(_ p: NSEvent.Phase) -> UInt8 {
        if p.contains(.began) { return 1 }
        if p.contains(.changed) || p.contains(.stationary) { return 2 }
        if p.contains(.ended) { return 4 }
        if p.contains(.cancelled) { return 8 }
        if p.contains(.mayBegin) { return 128 }
        return 0
    }

    /// NSEvent.momentumPhase → CGMomentumScrollPhase (begin 1 / continue 2 / end 3).
    static func cgMomentumPhase(_ p: NSEvent.Phase) -> UInt8 {
        if p.contains(.began) { return 1 }
        if p.contains(.changed) || p.contains(.stationary) { return 2 }
        if p.contains(.ended) || p.contains(.cancelled) { return 3 }
        return 0
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        onInput?(.key(keyCode: event.keyCode, down: true, modifiers: UInt64(event.modifierFlags.rawValue)))
    }
    override func keyUp(with event: NSEvent) {
        onInput?(.key(keyCode: event.keyCode, down: false, modifiers: UInt64(event.modifierFlags.rawValue)))
    }
    override func flagsChanged(with event: NSEvent) {
        let flags = event.modifierFlags
        let down = isModifierKeyDown(keyCode: event.keyCode, flags: flags)
        onInput?(.key(keyCode: event.keyCode, down: down, modifiers: UInt64(flags.rawValue)))
    }

    private func isModifierKeyDown(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        switch Int(keyCode) {
        case kVK_Shift, kVK_RightShift:       return flags.contains(.shift)
        case kVK_Control, kVK_RightControl:   return flags.contains(.control)
        case kVK_Option, kVK_RightOption:     return flags.contains(.option)
        case kVK_Command, kVK_RightCommand:   return flags.contains(.command)
        case kVK_CapsLock:                    return flags.contains(.capsLock)
        case kVK_Function:                    return flags.contains(.function)
        default:                              return false
        }
    }

    // MARK: - Synthetic cursor

    private func ensureCursorLayer() -> CALayer {
        if let cursorLayer { return cursorLayer }
        let l = CALayer()
        let cursor = NSCursor.arrow
        let size = cursor.image.size
        if let cg = cursor.image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            l.contents = cg
        }
        l.bounds = CGRect(origin: .zero, size: size)
        // hotSpot uses a top-left origin within the image; convert it to a unit anchorPoint in the layer (bottom-left origin) so the hot spot lands on position.
        let hot = cursor.hotSpot
        if size.width > 0, size.height > 0 {
            l.anchorPoint = CGPoint(x: hot.x / size.width, y: (size.height - hot.y) / size.height)
        }
        l.contentsScale = window?.backingScaleFactor ?? 2
        l.isHidden = true
        l.zPosition = 100   // always above the video layer
        layer?.addSublayer(l)
        cursorLayer = l
        return l
    }

    /// Mouse inside the content area → draw the synthetic cursor at p and hide the local cursor; outside
    /// (black bars) → hide the synthetic one and show the local one.
    /// Only take over the cursor when the pointer is really inside the view (otherwise a window resize/layout
    /// would use a stale lastMousePoint and wrongly hide the local cursor).
    private func updateCursor(at p: CGPoint) {
        let l = ensureCursorLayer()
        guard pointerInside else {
            l.isHidden = true
            setLocalCursor(hidden: false)
            return
        }
        let inContent = ContentLayout.normalize(point: p, content: contentRect()) != nil
        if inContent {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            l.position = p
            l.isHidden = false
            CATransaction.commit()
            setLocalCursor(hidden: true)
        } else {
            l.isHidden = true
            setLocalCursor(hidden: false)
        }
    }

    /// Hides/shows the local system cursor with balanced counts (NSCursor.hide/unhide are counted and must be paired).
    private func setLocalCursor(hidden: Bool) {
        guard hidden != localCursorHidden else { return }
        if hidden { NSCursor.hide() } else { NSCursor.unhide() }
        localCursorHidden = hidden
    }

    // MARK: - Horizontal edge panning (only with fillHeight and content wider than the view)

    private func updateEdgePan(at p: CGPoint) {
        let maxPan = ContentLayout.maxPanX(videoSize: videoSize, bounds: bounds, fillHeight: fillHeight)
        guard maxPan > 0 else { setPanVelocity(0); return }
        let zone = RemoteControlView.edgeZone
        let maxSpeed = RemoteControlView.maxPanSpeed
        var v: CGFloat = 0
        if p.x < bounds.minX + zone {
            let depth = min(1, (bounds.minX + zone - p.x) / zone)   // faster closer to the edge
            v = -maxSpeed * depth                                   // left: reveal content further left (decrease panX)
        } else if p.x > bounds.maxX - zone {
            let depth = min(1, (p.x - (bounds.maxX - zone)) / zone)
            v = maxSpeed * depth                                    // right: reveal content further right (increase panX)
        }
        setPanVelocity(v)
    }

    private func setPanVelocity(_ v: CGFloat) {
        panVelocity = v
        if v != 0 { startPanTimer() } else { stopPanTimer() }
    }

    private func startPanTimer() {
        guard panTimer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60.0, target: self, selector: #selector(panTick), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)   // .common: keep firing during drags/scrolls too
        panTimer = t
    }

    private func stopPanTimer() {
        panTimer?.invalidate()
        panTimer = nil
    }

    @objc private func panTick() {
        guard panVelocity != 0 else { stopPanTimer(); return }
        let maxPan = ContentLayout.maxPanX(videoSize: videoSize, bounds: bounds, fillHeight: fillHeight)
        let dt: CGFloat = 1.0 / 60.0
        let newPan = min(max(0, panX + panVelocity * dt), maxPan)
        if newPan == panX { stopPanTimer(); return }   // hit the boundary; idling is pointless (moving the mouse restarts it)
        panX = newPan                                  // didSet → applyContentLayout re-lays out the picture
        // After panning, the remote coordinate under a fixed screen point changed → resend a move so the Studio cursor follows; the synthetic cursor stays at the same screen point.
        emit(at: lastMousePoint)
        updateCursor(at: lastMousePoint)
    }

    deinit {
        if localCursorHidden { NSCursor.unhide() }
        panTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }
}
