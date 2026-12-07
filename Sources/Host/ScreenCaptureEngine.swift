import ScreenCaptureKit
import CoreMedia

enum CaptureError: Error { case noDisplay }

final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    var onSampleBuffer: ((CMSampleBuffer) -> Void)?
    /// System audio callback (what the host is playing). Fires on a separate audio queue so it doesn't contend with video.
    var onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    var onError: ((Error) -> Void)?
    /// When the screen is idle (ScreenCaptureKit only delivers `.complete` frames on content changes),
    /// resend the **last frame** at a low rate (forced keyframe). Otherwise an idle screen produces no
    /// frames → a newly joined client sees only black until something moves.
    var onIdleResend: ((CVImageBuffer, CMTime) -> Void)?

    /// Cap on the capture resolution's long edge (pixels). Set to ~1920 in WAN mode: a lower resolution
    /// looks **much better at the same bitrate** (1080p at 4Mbps is far sharper than 5K). nil = native
    /// resolution (LAN default). Coordinates are normalized to 0..1 throughout, so downscaling doesn't
    /// affect remote-control mapping.
    var maxDimension: Int?

    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "icu.lucas.RemoteMac.capture.samples")
    private let audioQueue = DispatchQueue(label: "icu.lucas.RemoteMac.capture.audio")
    // Idle resend: cache the last frame + last delivery time (seconds, host clock); the timer and .screen callback both run on sampleQueue, so no lock.
    private var lastImageBuffer: CVImageBuffer?
    private var lastDeliverySeconds: Double = 0
    private var idleTimer: DispatchSourceTimer?
    private static let idleResendInterval = 0.5   // resend period while idle (seconds)

    /// Scales the capture resolution proportionally to the long-edge cap (HEVC needs even sides, round down to even). maxDimension nil or screen already smaller → unchanged.
    static func outputSize(displayW: Int, displayH: Int, maxDimension: Int?) -> (width: Int, height: Int) {
        guard let maxDim = maxDimension, maxDim > 0 else { return (displayW, displayH) }
        let longEdge = max(displayW, displayH)
        guard longEdge > maxDim else { return (displayW, displayH) }
        let scale = Double(maxDim) / Double(longEdge)
        func even(_ x: Double) -> Int { let v = Int(x.rounded()); return max(2, v - (v % 2)) }
        return (even(Double(displayW) * scale), even(Double(displayH) * scale))
    }

    /// Starts capture. Calls back on the **main queue** when done: `error == nil` means success.
    /// Deliberately uses SCK's callback API rather than async/await: the caller (HostController's
    /// backoff self-healing) runs in a main-thread context, the callback style avoids @Sendable
    /// cross-isolation warnings, and it matches the repo-wide Dispatch style.
    func start(completion: @escaping (Error?) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error { completion(error); return }
                guard let display = DisplaySelector.main(from: content?.displays ?? [],
                                                         preferring: CGMainDisplayID()) else {
                    completion(CaptureError.noDisplay); return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let (w, h) = ScreenCaptureEngine.outputSize(displayW: display.width, displayH: display.height,
                                                            maxDimension: self.maxDimension)
                if w != display.width { NSLog("[RemoteMac] WAN downscale %dx%d → %dx%d", display.width, display.height, w, h) }
                // showsCursor=false: the system cursor isn't in the picture. The client draws its own
                // composited cursor (zero latency, always accurate), avoiding "the system doesn't render
                // the cursor during injected moves → pointer invisible" and the double-cursor problem.
                let settings = CaptureSettings(width: w, height: h, fps: 60, showsCursor: false)
                let config = settings.makeStreamConfiguration()
                let stream = SCStream(filter: filter, configuration: config, delegate: self)
                do {
                    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.sampleQueue)
                } catch {
                    completion(error); return
                }
                // Audio output: failure isn't fatal (remote control works without sound), just log it.
                if config.capturesAudio {
                    do { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.audioQueue) }
                    catch { NSLog("[RemoteMac] Failed to add audio output (continuing without sound): \(error)") }
                }
                stream.startCapture { [weak self] err in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if let err { completion(err); return }
                        self.stream = stream
                        self.startIdleResend()
                        completion(nil)
                    }
                }
            }
        }
    }

    /// Idle resend heartbeat: no new `.complete` frame for about `idleResendInterval` → resend the cached last frame once (forced keyframe).
    private func startIdleResend() {
        let timer = DispatchSource.makeTimerSource(queue: sampleQueue)
        timer.schedule(deadline: .now() + Self.idleResendInterval, repeating: Self.idleResendInterval)
        timer.setEventHandler { [weak self] in
            guard let self, let pb = self.lastImageBuffer else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            if now.seconds - self.lastDeliverySeconds >= Self.idleResendInterval * 0.8 {
                self.lastDeliverySeconds = now.seconds
                self.onIdleResend?(pb, now)
            }
        }
        timer.resume()
        idleTimer = timer
    }

    /// Immediately delivers the last frame again (via `onRedeliver`). Used right after the sender's
    /// backlog clears, if frames were skipped while it was backed up: otherwise the last frame when a
    /// drag stops is skipped and the client stays out of date until the idle resend (0.5s).
    var onRedeliver: ((CVImageBuffer, CMTime) -> Void)?
    func redeliverLastFrame() {
        sampleQueue.async { [weak self] in
            guard let self, self.stream != nil, let pb = self.lastImageBuffer else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            self.lastDeliverySeconds = now.seconds
            self.onRedeliver?(pb, now)
        }
    }

    func stop() {
        idleTimer?.cancel(); idleTimer = nil
        // lastImageBuffer is read/written on the capture queue (frame callback and resend timer both
        // run on sampleQueue); clear it on that queue to avoid a cross-thread ARC race with an
        // in-flight frame callback.
        sampleQueue.async { [weak self] in self?.lastImageBuffer = nil }
        stream?.stopCapture { _ in }
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRaw),
                  status == .complete else { return }
            // Cache the last frame + delivery time for idle resend (host clock, same source as the CMClockGetHostTimeClock the resend uses).
            if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) {
                lastImageBuffer = pb
                lastDeliverySeconds = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
            }
            onSampleBuffer?(sampleBuffer)
        case .audio:
            onAudioSampleBuffer?(sampleBuffer)
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }
}
