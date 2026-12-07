import AppKit
import AVFoundation
import CoreMedia

/// Video rendering view.
///
/// ## Default: low-latency mode (display as soon as decoded)
/// Remote desktop must feel responsive: an extra few tens of ms per frame is noticeable when
/// dragging a window. By default every frame is tagged `DisplayImmediately`, so it goes on screen
/// at the next refresh after decoding with no buffering; network jitter shows up as an occasional
/// early/late frame rather than overall latency. `REMOTEMAC_SMOOTH=1` switches back to the jitter
/// buffer below (smoother, 25–160ms more latency, good for watching video).
///
/// ## Optional: jitter-buffer mode. Timebase playback via `AVSampleBufferDisplayLayer` +
/// `AVSampleBufferRenderSynchronizer`: frames carry absolute PTS, and aligning the timebase to
/// (PTS - targetDelay) yields a jitter buffer that "shows frames at PTS pace after targetDelay".
///
/// ## Adaptive jitter buffer v2 (2026-06-10, redone after adversarial review)
/// Review found v1, which resized the buffer by re-anchoring the timebase, froze/skipped frames and
/// only ever ratcheted up. v2 stands on two legs:
/// 1) **Hold the level with playback rate (not timebase jumps)**: level too low → `rate<1` slows
///    slightly to refill; too high → `rate>1` speeds up slightly to drain. A ±3% rate change is
///    invisible, and as a feedback integrator it converges to target with zero steady-state error,
///    **smooth throughout, no skipped or frozen frames**.
/// 2) **Adaptive target, raised and lowered by the same signal, robust to outliers**: each window
///    counts "near-underrun frames"; above a threshold → raise target, a whole window with zero
///    underruns → lower it. A single spike neither triggers a raise nor interrupts lowering →
///    converges to the smallest buffer that just absorbs the current jitter.
/// Only "large disturbances (|error| > 200ms, pause/burst refill)" and renderer failure hard
/// re-anchor (rare; one jump is acceptable).
class PreviewView: NSView {
    /// Jitter-buffer mode switch (`REMOTEMAC_SMOOTH=1`); low latency by default.
    static let smoothPlayback = ProcessInfo.processInfo.environment["REMOTEMAC_SMOOTH"] == "1"

    private let displayLayer = AVSampleBufferDisplayLayer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var started = false

    /// Remote video pixel size (width × height), tracked by `enqueue` from the sample format
    /// description. .zero = no picture yet. The content rect and click normalization use it (`ContentLayout`).
    private(set) var videoSize: CGSize = .zero

    /// Content layout mode: false = letterbox, show everything (host preview default); true = fill height, overflow width + horizontal pan (client).
    var fillHeight = false
    /// Horizontal pan in fill-height mode (0…maxPanX), driven by the subclass's (RemoteControlView) edge panning.
    var panX: CGFloat = 0 { didSet { if panX != oldValue { applyContentLayout() } } }

    private var targetDelay = Adaptive.start
    private var currentRate: Float = 1.0
    private var framesInWindow = 0
    private var underrunInWindow = 0

    private enum Adaptive {
        static let start = 0.045           // start at 45ms: begin low-latency, raise only on real underruns (favor responsiveness)
        static let minDelay = 0.025        // floor 25ms
        static let maxDelay = 0.16         // ceiling 160ms
        static let underrunFloor = 0.010   // a frame with level < 10ms counts as one "near underrun"
        static let raiseStep = 0.02
        static let lowerStep = 0.008
        static let windowFrames = 300      // ~5s@60fps evaluation window
        static let raiseThreshold = 3      // > 3 near-underrun frames in a window → raise (ignores sporadic spikes)
        // Rate control (smoothly pulls the level back to target): rate = 1 + gain*(level-target), clamped to ±3%.
        static let gain = 0.4
        static let rateMin = 0.97
        static let rateMax = 1.03
        static let hardResync = 0.20       // |level-target| > 200ms → hard re-anchor (pause/burst reset)
    }

    override init(frame frameRect: NSRect) { super.init(frame: frameRect); setup() }
    required init?(coder: NSCoder) { super.init(coder: coder); setup() }

    private func setup() {
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true     // fill-height content overflows both sides; clip to bounds
        // frame is already the aspect-correct content rect, so .resize fills it exactly (no second letterbox).
        displayLayer.videoGravity = .resize
        layer?.addSublayer(displayLayer)
        if Self.smoothPlayback { synchronizer.addRenderer(displayLayer.sampleBufferRenderer) }
        applyContentLayout()
    }

    override func layout() {
        super.layout()
        applyContentLayout()
    }

    /// Positions the video layer from current videoSize/bounds/fillHeight/panX (called on subclass panning, window resize and first frame).
    func applyContentLayout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)   // apply layout instantly, no implicit-animation smear
        displayLayer.frame = ContentLayout.rect(videoSize: videoSize, bounds: bounds, fillHeight: fillHeight, panX: panX)
        CATransaction.commit()
    }

    /// Clears the picture → solid black (call on no signal/disconnect to avoid stale frames or garbage). The next frame rebuilds it.
    func clear() {
        displayLayer.sampleBufferRenderer.flush()
        if Self.smoothPlayback { synchronizer.setRate(0, time: .invalid) }
        started = false
        videoSize = .zero
        applyContentLayout()   // size zero → layer zero → only the black background remains
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        // Track video size (for content rect/click normalization); re-layout when it changes.
        if let dims = CMSampleBufferGetFormatDescription(sampleBuffer).map(CMVideoFormatDescriptionGetDimensions) {
            let newSize = CGSize(width: CGFloat(dims.width), height: CGFloat(dims.height))
            if newSize != videoSize { videoSize = newSize; applyContentLayout() }
        }
        let renderer = displayLayer.sampleBufferRenderer
        guard Self.smoothPlayback else {
            if renderer.status == .failed { renderer.flush() }   // decoder error: flush and start over (recovers at next keyframe)
            Self.markDisplayImmediately(sampleBuffer)
            renderer.enqueue(sampleBuffer)
            return
        }
        if renderer.status == .failed {
            renderer.flush()
            synchronizer.setRate(0, time: .invalid)
            started = false   // re-anchor after failure (keep the learned targetDelay)
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !started {
            hardAnchor(to: pts)
            started = true
            resetWindow()
        } else {
            let level = CMTimeGetSeconds(CMTimeSubtract(pts, synchronizer.currentTime()))
            regulate(level: level, pts: pts)
        }
        renderer.enqueue(sampleBuffer)
    }

    /// Rate-based level control + per-window adaptive target.
    private func regulate(level: Double, pts: CMTime) {
        let error = level - targetDelay

        // Large disturbance: hard re-anchor for a fast reset (rare).
        if abs(error) > Adaptive.hardResync {
            hardAnchor(to: pts)
            resetWindow()
            return
        }

        // Normal case: rate smoothly pulls the level back to target (anchor untouched → no skips, no freezes).
        let raw = 1.0 + Adaptive.gain * error
        let rate = Float(min(max(raw, Adaptive.rateMin), Adaptive.rateMax))
        if abs(rate - currentRate) > 0.001 {
            synchronizer.rate = rate
            currentRate = rate
        }

        // Adapt the target (once per window; raise and lower both use the near-underrun frame count).
        framesInWindow += 1
        if level < Adaptive.underrunFloor { underrunInWindow += 1 }
        if framesInWindow >= Adaptive.windowFrames {
            if underrunInWindow > Adaptive.raiseThreshold {
                let new = min(targetDelay + Adaptive.raiseStep, Adaptive.maxDelay)
                if new != targetDelay {
                    targetDelay = new
                    NSLog("[RemoteMac][buffer] ↑ %.0fms (near underrun %d/%d frames)", targetDelay * 1000, underrunInWindow, framesInWindow)
                }
            } else if underrunInWindow == 0, targetDelay > Adaptive.minDelay {
                targetDelay = max(targetDelay - Adaptive.lowerStep, Adaptive.minDelay)
                NSLog("[RemoteMac][buffer] ↓ %.0fms (no underruns in window)", targetDelay * 1000)
            }
            resetWindow()
        }
    }

    private static func markDisplayImmediately(_ sampleBuffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dict,
                             Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }

    private func resetWindow() {
        framesInWindow = 0
        underrunInWindow = 0
    }

    private func hardAnchor(to pts: CMTime) {
        let start = CMTimeSubtract(pts, CMTime(seconds: targetDelay, preferredTimescale: 1_000_000))
        synchronizer.setRate(1.0, time: start)
        currentRate = 1.0
    }
}
