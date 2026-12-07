import Foundation

/// Video frame ack (Client→Host, magic `ZKAK`): the client reports the PTS of every video frame it receives.
/// Wire format: `magic(4B) | pts(8B big-endian Int64, microseconds, same as VideoFramePacket.pts)`.
///
/// This tells the host how many sent frames are still in flight (`VideoPacer`). Frames in flight
/// too long mean the link (LAN Wi-Fi / relay up- or downlink) is queueing → pause **encoding** new
/// frames rather than piling them into the send buffer: every frame piled in delays all later
/// frames (the lag you feel when dragging a window). Acks also yield a measured round-trip time.
enum FrameAck {
    static let magic: [UInt8] = [0x5A, 0x4B, 0x41, 0x4B] // "ZKAK"

    static func encode(pts: Int64) -> Data {
        var d = Data(magic)
        withUnsafeBytes(of: pts.bigEndian) { d.append(contentsOf: $0) }
        return d
    }

    static func decode(_ data: Data) -> Int64? {
        guard data.count == 12, Array(data.prefix(4)) == magic else { return nil }
        let v = data.suffix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Int64(bitPattern: v)
    }
}

/// Sender-side video pacing: decides from ack-measured in-flight time whether to skip encoding the next frame.
///
/// - Each sent frame records (pts, send time); an ack for pts pops every record ≤ pts (frames the
///   relay dropped go with them) and yields one round-trip sample.
/// - Oldest in-flight frame waiting > baseline RTT (recent minimum) + `slack` → the link is
///   queueing → `shouldSkip` is true. Frames are skipped **before encoding**, so the reference
///   chain stays intact and the client never shows corruption.
/// - Congestion clears after frames were skipped → `didAck` returns true, telling the caller to
///   resend the latest picture now (otherwise the last frame of a drag is skipped and the
///   picture only catches up on the idle resend).
///
/// Threads: didSend (encoder callback thread), didAck (network queue), shouldSkip (capture queue) → all locked.
final class VideoPacer {
    struct Stats { var minRTT: Double?; var lastRTT: Double?; var inFlight: Int; var skipped: Int }

    private let slack: TimeInterval
    private let initialLimit: TimeInterval
    private let baselineWindow: TimeInterval
    private let now: () -> TimeInterval
    private let lock = NSLock()

    private var inFlight: [(pts: Int64, sentAt: TimeInterval)] = []
    private var minRTT: TimeInterval?
    private var windowMin: TimeInterval?
    private var windowStart: TimeInterval
    private var lastRTT: TimeInterval?
    private var skippedTotal = 0
    private var skippedSinceSend = false
    private static let maxTracked = 600
    /// No ack yet this session and the first frame went out longer ago than this → assume the
    /// peer does not ack (older version) and disable pacing; otherwise we would skip frames forever
    /// and freeze the picture. Any ack re-enables it.
    private static let noAckGiveUp: TimeInterval = 2
    private var acked = false
    private var disabled = false

    init(slack: TimeInterval = 0.035, initialLimit: TimeInterval = 0.15, baselineWindow: TimeInterval = 10,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.slack = slack
        self.initialLimit = initialLimit
        self.baselineWindow = baselineWindow
        self.now = now
        self.windowStart = now()
    }

    /// New session: clear in-flight records and the baseline (the link may have changed).
    func reset() {
        lock.lock(); defer { lock.unlock() }
        inFlight.removeAll()
        minRTT = nil; windowMin = nil; lastRTT = nil
        windowStart = now()
        skippedSinceSend = false
        acked = false
        disabled = false
    }

    func didSend(pts: Int64) {
        lock.lock(); defer { lock.unlock() }
        inFlight.append((pts, now()))
        if inFlight.count > Self.maxTracked { inFlight.removeFirst(inFlight.count - Self.maxTracked) }
        skippedSinceSend = false
    }

    /// Records an ack. Returns true if congestion just cleared after frames were skipped; resend the latest picture now.
    @discardableResult
    func didAck(pts: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let idx = inFlight.lastIndex(where: { $0.pts == pts }) else { return false }
        let t = now()
        let rtt = t - inFlight[idx].sentAt
        inFlight.removeFirst(idx + 1)
        acked = true
        disabled = false
        lastRTT = rtt
        // Baseline = minimum RTT in a sliding window (on rollover, take the previous window's minimum to track link changes).
        windowMin = min(windowMin ?? rtt, rtt)
        minRTT = min(minRTT ?? rtt, rtt)
        if t - windowStart > baselineWindow {
            minRTT = windowMin
            windowMin = nil
            windowStart = t
        }
        return skippedSinceSend && !congestedLocked(at: t)
    }

    /// Whether to skip (not encode) this frame. Counts a skip when true.
    func shouldSkip() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard congestedLocked(at: now()) else { return false }
        skippedTotal += 1
        skippedSinceSend = true
        return true
    }

    func stats() -> Stats {
        lock.lock(); defer { lock.unlock() }
        return Stats(minRTT: minRTT, lastRTT: lastRTT, inFlight: inFlight.count, skipped: skippedTotal)
    }

    private func congestedLocked(at t: TimeInterval) -> Bool {
        guard !disabled, let oldest = inFlight.first else { return false }
        if !acked && t - oldest.sentAt > Self.noAckGiveUp {
            disabled = true
            inFlight.removeAll()
            NSLog("[RemoteMac] Client does not ack video frames (older version?), disabling send pacing")
            return false
        }
        let limit = minRTT.map { $0 + slack } ?? initialLimit
        return t - oldest.sentAt > limit
    }
}
