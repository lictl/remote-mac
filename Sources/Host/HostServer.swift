import Network
import Foundation

/// Host 端网络服务(局域网 Bonjour 监听 / 外网出站连中转),承载协议 v2(见 SecureChannel.swift)。
///
/// ## 先认证,后生效
/// 每条连接都是一个 `Link`:收到 HELLO → 回 CHALLENGE → 验 CONFIRM 通过才成为**活动会话**。
/// 未认证的连接既不能注入输入,也不能顶掉现有会话;口令不符直接断开(局域网)。
/// 新会话认证成功后才替换旧会话(同一控制端重连 / 换一台已配对的控制端)。
///
/// ## 线程
/// 除 `activeSession`(发送线程也读,锁保护)外,所有可变状态只在内部串行队列上读写;
/// 所有回调都在内部队列上触发。
final class HostServer {
    /// 已认证会话开始(控制端可用)。
    var onSessionStarted: (() -> Void)?
    /// 活动会话结束(断开/被替换/对端离线/stop)。上层应在此释放被控端上"按住"的键。
    var onSessionEnded: (() -> Void)?
    var onInputEvent: ((InputEvent) -> Void)?
    var onClipboard: ((String) -> Void)?
    /// 控制端链路反馈(近 1s 收帧 fps),供自适应码率。
    var onFeedback: ((Double) -> Void)?
    /// 控制端关键帧请求(ZKKR)。
    var onKeyframeRequest: (() -> Void)?
    /// 中转拒绝本端加入(房间令牌不符:远控码被另一对设备占用)。仅外网模式。
    var onRelayRejected: (() -> Void)?
    /// 有连接因配对口令不符被拒(仅日志/提示用)。
    var onAuthFailed: (() -> Void)?
    /// 视频链路刚从排队中恢复、且期间跳过过帧 → 上层应立即补发最新画面。
    var onVideoBacklogCleared: (() -> Void)?

    /// 基于控制端帧回执的发送节流(见 FrameAck.swift)。
    let videoPacer = VideoPacer()

    /// 链路正在排队 → 跳过编码这一帧(捕获线程调用)。
    func shouldSkipVideoFrame() -> Bool { videoPacer.shouldSkip() }

    /// 一条连接及其协议状态(仅内部队列访问)。
    private final class Link {
        let conn: NWConnection
        let isRelay: Bool
        var framer = StreamFramer()
        var pending: HostHandshake?
        /// 对端地址(局域网未认证连接按来源限额用)。
        var remoteHost: String {
            if case .hostPort(let host, _) = conn.endpoint { return "\(host)" }
            return "\(conn.endpoint)"
        }
        init(conn: NWConnection, isRelay: Bool) { self.conn = conn; self.isRelay = isRelay }
    }

    private let queue = DispatchQueue(label: "icu.lucas.RemoteMac.host.server")
    private var keys: PairingKeys?
    private var listener: NWListener?
    private var relayConfig: RelayConfig?
    private var relayLink: Link?
    private var lanLinks: [Link] = []

    /// 未认证局域网连接的上限(防资源耗尽):总数与单个来源地址。满了就**挤掉最老的**未认证连接,
    /// 而不是拒绝新来的——否则同网攻击者挂几条空连接就能把真正的控制端挡在门外。
    private static let maxPendingLinks = 8
    private static let maxPendingPerHost = 2
    private static let handshakeTimeout: TimeInterval = 10
    private static let relayRetryDelay: TimeInterval = 2
    /// 被中转以令牌不符拒绝后放慢重试(房间被占用时不必每 2s 敲一次门)。
    private static let relayRejectedRetryDelay: TimeInterval = 15
    private var relayWasRejected = false

    /// 活动会话:写在内部队列,读还来自编码/音频/主线程(发送)。锁保护;读出的元组在锁外使用是安全的
    /// (Link.conn 为 let,SecureSession 自带锁)。
    private let activeLock = NSLock()
    private var _active: (link: Link, session: SecureSession)?
    private var active: (link: Link, session: SecureSession)? {
        get { activeLock.lock(); defer { activeLock.unlock() }; return _active }
        set { activeLock.lock(); _active = newValue; activeLock.unlock() }
    }

    // MARK: - 启停

    /// 局域网:Bonjour 广播 `_remotemac._tcp` 并接受连接。线程安全(工作体在内部队列)。
    func start(serviceName: String = HostIdentity.displayName, hostID: String = HostIdentity.id, keys: PairingKeys) {
        queue.async { [weak self] in
            guard let self else { return }
            self.keys = keys
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true   // 关闭 Nagle:小包立即发,避免实时流"攒包→突发"
            guard let listener = try? NWListener(using: NWParameters(tls: nil, tcp: tcp)) else {
                NSLog("[RemoteMac] HostServer 启动失败:无法创建 NWListener")
                return
            }
            listener.service = NWListener.Service(name: serviceName, type: LANService.type, domain: nil,
                                                  txtRecord: LANService.txtRecord(hostID: hostID))
            listener.newConnectionHandler = { [weak self] conn in self?.acceptLAN(conn) }
            listener.start(queue: self.queue)
            self.listener = listener
        }
    }

    /// 外网:出站连中转(断线 2s 重连)。线程安全(工作体在内部队列)。
    func startRelay(_ config: RelayConfig, keys: PairingKeys) {
        queue.async { [weak self] in
            guard let self else { return }
            self.dropRelayLink()
            self.relayConfig = config
            self.keys = keys
            self.connectToRelay()
        }
    }

    /// 停止监听与所有连接,结束活动会话。刻意**强捕获 self**:上层 stop 后可能立刻释放本对象,
    /// 弱捕获会跳过清理 → 连接/监听泄漏。
    /// `waitUntilDone`:退出/切换角色时用,保证会话结束回调(释放按住的键)在返回前已执行。
    /// 仅可从非内部队列调用(主线程)。
    func stop(waitUntilDone: Bool = false) {
        let work = {
            self.relayConfig = nil   // 停止外网重连循环
            self.keys = nil
            self.endActiveSession()
            self.dropRelayLink()
            self.lanLinks.forEach { $0.conn.cancel() }
            self.lanLinks.removeAll()
            self.listener?.cancel()
            self.listener = nil
        }
        if waitUntilDone { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    /// 局域网监听端口(测试用;未就绪为 nil)。
    var lanPort: UInt16? { queue.sync { listener?.port?.rawValue } }

    // MARK: - 连接管理(内部队列)

    private func acceptLAN(_ conn: NWConnection) {
        guard keys != nil else { conn.cancel(); return }
        let link = Link(conn: conn, isRelay: false)
        let activeLink = active?.link
        let pending = lanLinks.filter { $0 !== activeLink }
        let sameHost = pending.filter { $0.remoteHost == link.remoteHost }
        if sameHost.count >= Self.maxPendingPerHost {
            evict(sameHost[0])
        } else if pending.count >= Self.maxPendingLinks {
            evict(pending[0])
        }
        lanLinks.append(link)
        conn.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link else { return }
            switch state {
            case .ready: self.receive(on: link)
            case .failed, .cancelled: self.linkClosed(link)
            default: break
            }
        }
        conn.start(queue: queue)
        // 认证时限:到点仍未成为活动会话 → 断开(防止占着未认证名额)。
        queue.asyncAfter(deadline: .now() + Self.handshakeTimeout) { [weak self, weak link] in
            guard let self, let link, self.isLive(link), self.active?.link !== link else { return }
            NSLog("[RemoteMac] 局域网连接认证超时,断开")
            link.conn.cancel()
        }
    }

    private func evict(_ link: Link) {
        NSLog("[RemoteMac] 未认证连接过多,断开最老的一条")
        lanLinks.removeAll { $0 === link }
        link.conn.cancel()
    }

    private func connectToRelay() {
        guard let config = relayConfig, let keys, let port = NWEndpoint.Port(rawValue: config.port) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let conn = NWConnection(host: NWEndpoint.Host(config.host), port: port,
                                using: NWParameters(tls: nil, tcp: tcp))
        let link = Link(conn: conn, isRelay: true)
        relayLink = link
        conn.stateUpdateHandler = { [weak self, weak link] state in
            guard let self, let link, link === self.relayLink else { return }
            switch state {
            case .ready:
                self.relayWasRejected = false
                conn.send(content: config.handshake(role: "HOST", keys: keys), completion: .contentProcessed { _ in })
                NSLog("[RemoteMac] 已连中转 %@:%d room=%@", config.host, Int(config.port), config.room)
                self.receive(on: link)
            case .failed, .cancelled:
                self.linkClosed(link)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func dropRelayLink() {
        guard let link = relayLink else { return }
        relayLink = nil   // 先置空 → 迟到的 .cancelled 因身份失配被忽略,不会触发重连
        if active?.link === link { endActiveSession() }
        link.conn.cancel()
    }

    private func isLive(_ link: Link) -> Bool {
        link === relayLink || lanLinks.contains { $0 === link }
    }

    private func linkClosed(_ link: Link) {
        if active?.link === link { endActiveSession() }
        lanLinks.removeAll { $0 === link }
        guard link === relayLink else { return }
        relayLink = nil
        let delay = relayWasRejected ? Self.relayRejectedRetryDelay : Self.relayRetryDelay
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.relayConfig != nil, self.relayLink == nil else { return }
            self.connectToRelay()
        }
    }

    // MARK: - 会话

    private func activate(_ link: Link, _ session: SecureSession) {
        if let old = active {
            endActiveSession()
            // 局域网:新的已认证连接取代旧连接(旧的才在此刻被断开——认证之前谁也踢不掉它)。
            if old.link !== link { old.link.conn.cancel() }
        }
        active = (link, session)
        videoPacer.reset()
        onSessionStarted?()
    }

    private func endActiveSession() {
        guard active != nil else { return }
        active = nil
        onSessionEnded?()
    }

    // MARK: - 收

    private func receive(on link: Link) {
        link.conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self, weak link] data, _, isComplete, error in
            guard let self, let link, self.isLive(link) else { return }
            if let data, !data.isEmpty {
                for frame in link.framer.append(data) {
                    guard self.handle(frame, on: link) else {
                        link.conn.cancel()   // 协议违规(局域网未认证方乱发/口令不符)→ 断开
                        return
                    }
                }
            }
            if link.framer.poisoned {
                NSLog("[RemoteMac] 反向流帧长异常,断开连接")
                link.conn.cancel()
                return
            }
            if error == nil && !isComplete {
                self.receive(on: link)
            } else {
                // 出错或对端半关:统一 cancel,由 stateUpdateHandler(.cancelled)收尾/重连。
                link.conn.cancel()
            }
        }
    }

    /// 处理一帧。返回 false = 应断开该连接。
    /// 中转链路上只会有经房间令牌准入的对端,协议异常只丢帧不断链;局域网未认证连接一律从严。
    private func handle(_ frame: Data, on link: Link) -> Bool {
        if link.isRelay {
            if RelayControl.decodePresence(frame) != nil {
                // 控制端离开,或中转换上了它的新连接(重连)→ 旧会话作废(释放按键/停编码);
                // 新连接会重新握手。
                if active?.link === link { endActiveSession() }
                return true
            }
            if RelayControl.decodeReject(frame) != nil {
                NSLog("[RemoteMac] 中转拒绝加入:房间令牌不符(远控码被占用?)")
                relayWasRejected = true
                onRelayRejected?()
                return false
            }
        }
        guard let keys, let type = Handshake.type(of: frame) else { return link.isRelay }

        switch type {
        case .hello:
            // 局域网连接认证一次即可;中转链路上控制端重连会重新握手。
            if !link.isRelay && active?.link === link { return true }
            guard let hs = HostHandshake(keys: keys, hello: frame) else { return link.isRelay }
            link.pending = hs
            link.conn.send(content: StreamFramer.frame(hs.challengeMessage), completion: .contentProcessed { _ in })
            return true
        case .confirm:
            guard let hs = link.pending else { return link.isRelay }
            link.pending = nil
            guard let session = hs.verifyConfirm(frame) else {
                NSLog("[RemoteMac] 控制端配对口令不符,拒绝")
                onAuthFailed?()
                return link.isRelay
            }
            activate(link, session)
            return true
        case .data:
            guard let current = active, current.link === link else { return link.isRelay }
            if let plain = current.session.open(frame) { dispatch(plain) }   // 篡改/重放 → 丢帧
            return true
        case .challenge:
            return link.isRelay
        }
    }

    /// 已认证明文按 magic 分流:剪贴板(ZKC1)/ 链路反馈(ZKFB)/ 关键帧请求(ZKKR)/ 输入事件。
    private func dispatch(_ plain: Data) {
        let head = Array(plain.prefix(4))
        if head == ClipboardMessage.magic {
            if let text = ClipboardMessage.decode(plain) { onClipboard?(text) }
        } else if head == FeedbackMessage.magic {
            if let fps = FeedbackMessage.decode(plain) { onFeedback?(fps) }
        } else if let pts = FrameAck.decode(plain) {
            if videoPacer.didAck(pts: pts) { onVideoBacklogCleared?() }
        } else if KeyframeRequest.isRequest(plain) {
            onKeyframeRequest?()
        } else if let event = InputEvent.decode(plain) {
            onInputEvent?(event)
        }
    }

    // MARK: - 发

    func send(_ packet: VideoFramePacket) {
        if sendFramed(packet.encode()) { videoPacer.didSend(pts: packet.pts) }
    }
    func send(_ packet: AudioPacket) { sendFramed(packet.encode()) }
    func sendClipboard(_ text: String) { sendFramed(ClipboardMessage.encode(text)) }

    /// 只发给**已认证的活动会话**;无会话/未就绪 → 丢弃(实时流不重传)。可从任意线程调。
    @discardableResult
    private func sendFramed(_ payload: Data) -> Bool {
        guard let current = active, case .ready = current.link.conn.state else { return false }
        return current.session.seal(payload) { sealed in
            current.link.conn.send(content: StreamFramer.frame(sealed), completion: .contentProcessed { _ in })
        }
    }
}
