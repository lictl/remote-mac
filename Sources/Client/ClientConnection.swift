import Network
import Foundation

/// Client 端连接(局域网 Bonjour 发现直连 / 外网连中转),承载协议 v2(见 SecureChannel.swift)。
///
/// 握手时机:局域网在 TCP 就绪后立即发 HELLO;外网在中转报"被控端在线"后发(之前对端不在,发了也被丢)。
/// 未在时限内完成握手会换新 nonce 重试(中转慢链路可能丢掉 CHALLENGE)。只有握手成功后才收发数据。
final class ClientConnection {
    var onPacket: ((VideoFramePacket) -> Void)?
    var onAudioPacket: ((AudioPacket) -> Void)?
    var onClipboard: ((String) -> Void)?
    /// 中转告知被控端是否在线。仅外网模式。
    var onPeerPresence: ((Bool) -> Void)?
    /// 连接状态文案(供 UI)。
    var onStateChange: ((String) -> Void)?
    /// 传输层就绪(TCP 连上被控端/中转)。供上层区分"连不上"与"连上了但没进会话"。
    var onReady: (() -> Void)?
    /// 与被控端**认证成功**、会话建立(此后输入/画面才会通)。
    var onSessionReady: (() -> Void)?
    /// 认证失败(口令不符 / 中转拒绝房间令牌)。参数为给用户看的原因。
    var onAuthFailed: ((String) -> Void)?
    /// 连接断开/失败。
    var onDisconnect: (() -> Void)?

    // 以下状态只在内部串行队列读写(session 除外,见下)。
    private let queue = DispatchQueue(label: "com.zhikong.client.conn")
    private var browser: NWBrowser?
    private var framer = StreamFramer()
    private var relayConfig: RelayConfig?
    private var keys: PairingKeys?
    private var handshake: ClientHandshake?
    private var peerPresent = false
    private static let handshakeRetry: TimeInterval = 3
    /// 局域网:当前连的被控端,以及本轮已因口令不符排除的被控端(同网可能有多台被控端)。
    private var lanEndpoint: NWEndpoint?
    private var rejectedEndpoints: Set<NWEndpoint> = []

    // MARK: - 尝试代号(防迟到回调)
    //
    // 回调在内部队列上触发,上层再 async 到主线程处理。若用户在此期间取消/重连,已排队的旧回调
    // 不能作用于新一轮尝试。做法:start/reconnect/stop 在**调用线程**同步递增 `epoch`,并在内部队列上把
    // `callbackEpoch` 设成同一值;上层在回调里(内部队列上)读 `callbackEpoch`,到主线程后用
    // `isCurrent(_:)` 比对,不符即丢弃。
    private let epochLock = NSLock()
    private var _epoch: UInt64 = 0
    /// 仅在内部队列读写:触发回调时所属的那一轮尝试。
    private(set) var callbackEpoch: UInt64 = 0

    private func bumpEpoch() -> UInt64 {
        epochLock.lock(); defer { epochLock.unlock() }
        _epoch &+= 1
        return _epoch
    }

    /// 该代号是否仍是最新一轮尝试(任意线程)。
    func isCurrent(_ epoch: UInt64) -> Bool {
        epochLock.lock(); defer { epochLock.unlock() }
        return epoch == _epoch
    }

    /// 当前连接与已认证会话:写在内部队列,读还来自主线程(发送输入/剪贴板)。锁保护。
    private let stateLock = NSLock()
    private var _connection: NWConnection?
    private var _session: SecureSession?
    private var connection: NWConnection? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _connection }
        set { stateLock.lock(); _connection = newValue; stateLock.unlock() }
    }
    private var session: SecureSession? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _session }
        set { stateLock.lock(); _session = newValue; stateLock.unlock() }
    }

    // MARK: - 启停

    /// 局域网:Bonjour 发现首个被控端即连接。
    func start(keys: PairingKeys) {
        let epoch = bumpEpoch()
        queue.async { [weak self] in
            guard let self else { return }
            self.callbackEpoch = epoch
            self.keys = keys
            self.relayConfig = nil
            self.rejectedEndpoints = []
            self.browser?.cancel()
            let browser = NWBrowser(for: .bonjour(type: "_zhikong._tcp", domain: nil), using: .init())
            browser.browseResultsChangedHandler = { [weak self] _, _ in
                guard let self, self.connection == nil else { return }
                self.connectToNextLANHost()
            }
            browser.start(queue: self.queue)
            self.browser = browser
            self.onStateChange?("正在搜索被控 Mac…")
        }
    }

    /// 外网:连中转(换远控码也走这里)。旧连接的迟到回调因身份失配被忽略。
    func reconnect(to config: RelayConfig, keys: PairingKeys) {
        let epoch = bumpEpoch()
        queue.async { [weak self] in
            guard let self else { return }
            self.callbackEpoch = epoch
            self.relayConfig = config
            self.keys = keys
            let old = self.connection
            self.resetLinkState()
            old?.cancel()
            self.onStateChange?("正在连接中转(房间 \(config.room))…")
            self.connectToRelay()
        }
    }

    /// 停止发现/连接。刻意**强捕获 self**(见 HostServer.stop)。
    func stop() {
        let epoch = bumpEpoch()
        queue.async {
            self.callbackEpoch = epoch
            self.relayConfig = nil   // 停止外网重连循环
            self.keys = nil
            let old = self.connection
            self.resetLinkState()
            old?.cancel()
            self.browser?.cancel()
            self.browser = nil
        }
    }

    private func resetLinkState() {
        connection = nil
        session = nil
        handshake = nil
        peerPresent = false
        lanEndpoint = nil
        framer = StreamFramer()
    }

    // MARK: - 连接(内部队列)

    private func connectToRelay() {
        guard let config = relayConfig, let keys, let port = NWEndpoint.Port(rawValue: config.port) else { return }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let conn = NWConnection(host: NWEndpoint.Host(config.host), port: port,
                                using: NWParameters(tls: nil, tcp: tcp))
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, conn === self.connection else { return }
            switch state {
            case .ready:
                conn.send(content: config.handshake(role: "CLIENT", keys: keys), completion: .contentProcessed { _ in })
                self.onStateChange?("已连中转(房间 \(config.room))")
                self.onReady?()
                self.receive(on: conn)
            case .failed, .cancelled:
                self.onStateChange?("中转断开,重连中…")
                self.onDisconnect?()
                self.resetLinkState()
                self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, self.relayConfig != nil, self.connection == nil else { return }
                    self.connectToRelay()
                }
            default:
                break
            }
        }
        resetLinkState()
        connection = conn
        conn.start(queue: queue)
    }

    /// 连 Bonjour 结果里第一个还没因口令不符被排除的被控端;都排除了 → 认证失败。
    private func connectToNextLANHost() {
        guard keys != nil, let results = browser?.browseResults else { return }
        if let next = results.first(where: { !rejectedEndpoints.contains($0.endpoint) }) {
            connect(to: next.endpoint)
        } else if !rejectedEndpoints.isEmpty {
            fail("配对口令不正确。请核对被控端窗口上显示的配对口令。")
        }
    }

    private func connect(to endpoint: NWEndpoint) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let conn = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, conn === self.connection else { return }
            switch state {
            case .ready:
                self.onStateChange?("已连接,正在验证配对口令…")
                self.onReady?()
                self.receive(on: conn)
                self.beginHandshake()
            case .failed, .cancelled:
                self.onStateChange?("连接断开")
                self.onDisconnect?()
                self.resetLinkState()
            default:
                break
            }
        }
        resetLinkState()
        lanEndpoint = endpoint
        connection = conn
        conn.start(queue: queue)
    }

    // MARK: - 握手

    private func beginHandshake() {
        guard let keys, let conn = connection, session == nil else { return }
        let hs = ClientHandshake(keys: keys)
        handshake = hs
        conn.send(content: StreamFramer.frame(hs.helloMessage), completion: .contentProcessed { _ in })
        // 时限内没完成 → 新 nonce 重试(仅当仍是同一次尝试、同一连接、对端仍在)。
        queue.asyncAfter(deadline: .now() + Self.handshakeRetry) { [weak self] in
            guard let self, self.session == nil, self.connection === conn,
                  self.handshake?.nonceC == hs.nonceC,
                  self.relayConfig == nil || self.peerPresent else { return }
            self.beginHandshake()
        }
    }

    // MARK: - 收

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            // 仅处理当前连接的回调(换房间/重连后旧连接的 in-flight 回调会迟到)。
            guard let self, conn === self.connection else { return }
            if let data, !data.isEmpty {
                for frame in self.framer.append(data) {
                    self.handle(frame)
                    guard conn === self.connection else { return }   // handle 内可能已断开
                }
            }
            if self.framer.poisoned {
                NSLog("[直控-Client] 接收流帧长异常,断开连接")
                conn.cancel()
                return
            }
            if error == nil && !isComplete {
                self.receive(on: conn)
            } else {
                conn.cancel()   // 统一由 stateUpdateHandler(.cancelled)收尾/重连
            }
        }
    }

    private func handle(_ frame: Data) {
        if relayConfig != nil {
            if let present = RelayControl.decodePresence(frame) {
                peerPresent = present
                onPeerPresence?(present)
                // 无论在场与否,旧会话都作废:presence=true 可能意味着中转换上了**新的**被控端连接
                // (它断线重连、中转顶掉旧连接),新连接上没有会话,必须重新握手——否则画面冻住、输入被丢。
                session = nil
                handshake = nil
                if present { beginHandshake() }
                return
            }
            if RelayControl.decodeReject(frame) != nil {
                fail("配对口令与被控端不一致(或该远控码已被其它设备占用)。")
                return
            }
        }
        switch Handshake.type(of: frame) {
        case .challenge:
            guard let hs = handshake, let conn = connection else { return }
            switch hs.handleChallenge(frame) {
            case .established(let confirm, let newSession):
                handshake = nil
                conn.send(content: StreamFramer.frame(confirm), completion: .contentProcessed { _ in })
                session = newSession
                onStateChange?("已连接")
                onSessionReady?()
            case .wrongSecret:
                wrongSecret()
            case .stale, .malformed:
                break
            }
        case .data:
            if let plain = session?.open(frame) { route(plain) }   // 篡改/重放 → 丢帧
        default:
            break
        }
    }

    /// 被控端的 MAC 验不过。局域网:排除这台、试同网其它被控端;外网:就是口令不符。
    private func wrongSecret() {
        guard relayConfig == nil, let endpoint = lanEndpoint else {
            fail("配对口令不正确。请核对被控端窗口上显示的配对口令。")
            return
        }
        rejectedEndpoints.insert(endpoint)
        let old = connection
        resetLinkState()
        old?.cancel()
        connectToNextLANHost()
    }

    /// 认证失败:停掉重连循环并断开(口令不对,重连也没用),通知上层。
    private func fail(_ reason: String) {
        relayConfig = nil
        keys = nil
        let old = connection
        resetLinkState()
        old?.cancel()
        browser?.cancel()
        browser = nil
        onAuthFailed?(reason)
    }

    /// 按 4 字节 magic 分流(ZKV1=视频,ZKA1=音频,ZKC1=剪贴板)。
    private func route(_ payload: Data) {
        guard payload.count >= 4 else { return }
        let magic = Array(payload.prefix(4))
        if magic == VideoFramePacket.magic {
            if let packet = VideoFramePacket.decode(payload) { onPacket?(packet) }
        } else if magic == AudioPacket.magic {
            if let packet = AudioPacket.decode(payload) { onAudioPacket?(packet) }
        } else if magic == ClipboardMessage.magic {
            if let text = ClipboardMessage.decode(payload) { onClipboard?(text) }
        }
    }

    // MARK: - 发

    func send(_ event: InputEvent) { sendFramed(event.encode()) }
    func sendClipboard(_ text: String) { sendFramed(ClipboardMessage.encode(text)) }
    func sendFeedback(fps: Double) { sendFramed(FeedbackMessage.encode(fps: fps)) }
    func sendFrameAck(pts: Int64) { sendFramed(FrameAck.encode(pts: pts)) }

    /// 向 Host 请求关键帧(ZKKR)。**限频 0.5s**,防中途加入时每个解不出的帧都请求一次。可从任意线程调。
    private let kfLock = NSLock()
    private var lastKeyframeRequest: TimeInterval = 0
    func requestKeyframe() {
        let now = ProcessInfo.processInfo.systemUptime
        kfLock.lock()
        guard now - lastKeyframeRequest >= 0.5 else { kfLock.unlock(); return }
        lastKeyframeRequest = now
        kfLock.unlock()
        sendFramed(KeyframeRequest.encode())
    }

    /// 仅在已认证会话上发送;否则静默丢弃(输入不重传)。可从任意线程调。
    private func sendFramed(_ payload: Data) {
        stateLock.lock()
        let conn = _connection, session = _session
        stateLock.unlock()
        guard let conn, let session, case .ready = conn.state else { return }
        session.seal(payload) { sealed in
            conn.send(content: StreamFramer.frame(sealed), completion: .contentProcessed { _ in })
        }
    }
}
