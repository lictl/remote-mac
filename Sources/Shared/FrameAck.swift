import Foundation

/// 视频帧回执(Client→Host,magic `ZKAK`):控制端每收到一帧视频就回报它的 PTS。
/// 线格式:`magic(4B) | pts(8B 大端 Int64,微秒,与 VideoFramePacket.pts 相同)`。
///
/// Host 据此知道"发出去的帧有多少还在路上"(`VideoPacer`):在途太久 = 链路(局域网 Wi-Fi /
/// 中转上下行)正在排队 → 暂停**编码**新帧,而不是把帧继续堆进发送缓冲——堆进去的每一帧
/// 都会让之后所有画面多等一截(拖窗口时的"跟手延迟")。回执也顺带给出实测往返时延。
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

/// 发送端视频节流:基于帧回执的"在途时长"决定是否跳过编码下一帧。
///
/// - 每发出一帧记 (pts, 发送时刻);收到回执 pts → 弹出所有 ≤ pts 的记录(中转丢掉的帧随之出队),
///   并得到一个往返样本。
/// - 最老在途帧的等待时长 > 基线往返(近期最小值)+ `slack` → 链路在排队 → `shouldSkip` 为真。
///   跳过的是**编码前**的帧,参考链不断,控制端不会花屏。
/// - 拥塞解除且期间跳过过帧 → `didAck` 返回 true,提示上层立即补发最新画面(否则拖动结束时
///   最后一帧被跳过,要等静止重发才对齐)。
///
/// 线程:didSend(编码回调线程)、didAck(网络队列)、shouldSkip(捕获队列)→ 全部加锁。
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
    /// 本会话还没收到过任何回执、且首帧已发出超过此时长 → 认为对端不回执(旧版本),停用节流,
    /// 否则会永远跳帧、画面冻住。收到任一回执即恢复。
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

    /// 新会话:清空在途与基线(链路可能换了)。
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

    /// 记录回执;返回 true = 刚从拥塞恢复且期间跳过过帧,应立即补发最新画面。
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
        // 基线 = 滑动窗口内最小往返(窗口滚动时用上一窗的最小值,适应链路变化)。
        windowMin = min(windowMin ?? rtt, rtt)
        minRTT = min(minRTT ?? rtt, rtt)
        if t - windowStart > baselineWindow {
            minRTT = windowMin
            windowMin = nil
            windowStart = t
        }
        return skippedSinceSend && !congestedLocked(at: t)
    }

    /// 是否应跳过(不编码)这一帧。为真时记一次跳帧。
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
            NSLog("[RemoteMac] 控制端不回执视频帧(旧版本?),停用发送节流")
            return false
        }
        let limit = minRTT.map { $0 + slack } ?? initialLimit
        return t - oldest.sentAt > limit
    }
}
