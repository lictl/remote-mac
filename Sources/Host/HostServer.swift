import Network
import Foundation

/// Host-side network service (LAN Bonjour listener / outbound WAN connection to the relay), speaking protocol v2 (see SecureChannel.swift).
///
/// ## Authenticate first, then take effect
/// Each connection is a `Link`: on HELLO → reply CHALLENGE → only after CONFIRM verifies does it become the **active session**.
/// Unauthenticated connections can neither inject input nor displace the current session; a wrong passphrase disconnects (LAN).
/// A new session replaces the old one only after it authenticates (same controller reconnecting / switching to another paired controller).
///
/// ## Threading
/// Apart from `activeSession` (also read by sending threads, lock-protected), all mutable state is read and written only on the
/// internal serial queue. All callbacks fire on the internal queue.
final class HostServer {
    /// An authenticated session started (controller usable).
    var onSessionStarted: (() -> Void)?
    /// The active session ended (disconnect / replaced / peer offline / stop). The owner should release keys "held" on the host here.
    var onSessionEnded: (() -> Void)?
    var onInputEvent: ((InputEvent) -> Void)?
    var onClipboard: ((String) -> Void)?
    /// Controller link feedback (frames received in the last 1s, as fps), for adaptive bitrate.
    var onFeedback: ((Double) -> Void)?
    /// Controller keyframe request (ZKKR).
    var onKeyframeRequest: (() -> Void)?
    /// The relay refused to let us join (room token mismatch: the room code is taken by another device pair). WAN mode only.
    var onRelayRejected: (() -> Void)?
    /// A connection was refused because of a wrong pairing passphrase (for logging/notices only).
    var onAuthFailed: (() -> Void)?
    /// The video link just recovered from backlog and frames were skipped meanwhile → the owner should resend the latest frame now.
    var onVideoBacklogCleared: (() -> Void)?

    /// Send pacing based on the controller's frame acks (see FrameAck.swift).
    let videoPacer = VideoPacer()

    /// The link is backlogged → skip encoding this frame (called from the capture thread).
    func shouldSkipVideoFrame() -> Bool { videoPacer.shouldSkip() }

    /// One connection and its protocol state (internal queue only).
    private final class Link {
        let conn: NWConnection
        let isRelay: Bool
        var framer = StreamFramer()
        var pending: HostHandshake?
        /// Peer address (used for per-source limits on unauthenticated LAN connections).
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

    /// Limits on unauthenticated LAN connections (against resource exhaustion): total and per source address. When full, **evict the oldest**
    /// unauthenticated connection instead of refusing the new one; otherwise an attacker on the same network could lock out the real controller with a few idle connections.
    private static let maxPendingLinks = 8
    private static let maxPendingPerHost = 2
    private static let handshakeTimeout: TimeInterval = 10
    private static let relayRetryDelay: TimeInterval = 2
    /// After the relay rejects us for a token mismatch, retry more slowly (no need to knock every 2s while the room is taken).
    private static let relayRejectedRetryDelay: TimeInterval = 15
    private var relayWasRejected = false

    /// Active session: written on the internal queue, but also read from the encode/audio/main threads (sending). Lock-protected; using the
    /// tuple outside the lock is safe (Link.conn is a let, SecureSession has its own lock).
    private let activeLock = NSLock()
    private var _active: (link: Link, session: SecureSession)?
    private var active: (link: Link, session: SecureSession)? {
        get { activeLock.lock(); defer { activeLock.unlock() }; return _active }
        set { activeLock.lock(); _active = newValue; activeLock.unlock() }
    }

    // MARK: - Start/stop

    /// LAN: advertise `_remotemac._tcp` over Bonjour and accept connections. Thread-safe (work runs on the internal queue).
    func start(serviceName: String = HostIdentity.displayName, hostID: String = HostIdentity.id, keys: PairingKeys) {
        queue.async { [weak self] in
            guard let self else { return }
            self.keys = keys
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true   // disable Nagle: send small packets immediately, avoiding "batch → burst" in the real-time stream
            guard let listener = try? NWListener(using: NWParameters(tls: nil, tcp: tcp)) else {
                NSLog("[RemoteMac] HostServer failed to start: could not create NWListener")
                return
            }
            listener.service = NWListener.Service(name: serviceName, type: LANService.type, domain: nil,
                                                  txtRecord: LANService.txtRecord(hostID: hostID))
            listener.newConnectionHandler = { [weak self] conn in self?.acceptLAN(conn) }
            listener.start(queue: self.queue)
            self.listener = listener
        }
    }

    /// WAN: outbound connection to the relay (reconnects 2s after a drop). Thread-safe (work runs on the internal queue).
    func startRelay(_ config: RelayConfig, keys: PairingKeys) {
        queue.async { [weak self] in
            guard let self else { return }
            self.dropRelayLink()
            self.relayConfig = config
            self.keys = keys
            self.connectToRelay()
        }
    }

    /// Stops listening and all connections and ends the active session. Deliberately captures self **strongly**: the owner may release this
    /// object right after stop, and a weak capture would skip cleanup → leaked connections/listener.
    /// `waitUntilDone`: used on quit/role switch so the session-ended callback (releasing held keys) has run before returning.
    /// Call only from outside the internal queue (main thread).
    func stop(waitUntilDone: Bool = false) {
        let work = {
            self.relayConfig = nil   // stop the WAN reconnect loop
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

    /// LAN listening port (for tests; nil until ready).
    var lanPort: UInt16? { queue.sync { listener?.port?.rawValue } }

    // MARK: - Connection management (internal queue)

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
        // Authentication deadline: still not the active session when it fires → disconnect (so it can't hold an unauthenticated slot).
        queue.asyncAfter(deadline: .now() + Self.handshakeTimeout) { [weak self, weak link] in
            guard let self, let link, self.isLive(link), self.active?.link !== link else { return }
            NSLog("[RemoteMac] LAN connection authentication timed out, disconnecting")
            link.conn.cancel()
        }
    }

    private func evict(_ link: Link) {
        NSLog("[RemoteMac] Too many unauthenticated connections, dropping the oldest")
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
                NSLog("[RemoteMac] Connected to relay %@:%d room=%@", config.host, Int(config.port), config.room)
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
        relayLink = nil   // clear first → a late .cancelled is ignored by the identity check and won't trigger a reconnect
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

    // MARK: - Session

    private func activate(_ link: Link, _ session: SecureSession) {
        if let old = active {
            endActiveSession()
            // LAN: a new authenticated connection replaces the old one (only now is the old one dropped; nobody can kick it before authenticating).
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

    // MARK: - Receive

    private func receive(on link: Link) {
        link.conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self, weak link] data, _, isComplete, error in
            guard let self, let link, self.isLive(link) else { return }
            if let data, !data.isEmpty {
                for frame in link.framer.append(data) {
                    guard self.handle(frame, on: link) else {
                        link.conn.cancel()   // protocol violation (unauthenticated LAN peer sending junk / wrong passphrase) → disconnect
                        return
                    }
                }
            }
            if link.framer.poisoned {
                NSLog("[RemoteMac] Abnormal frame length on reverse stream, disconnecting")
                link.conn.cancel()
                return
            }
            if error == nil && !isComplete {
                self.receive(on: link)
            } else {
                // Error or peer half-close: just cancel; stateUpdateHandler(.cancelled) cleans up / reconnects.
                link.conn.cancel()
            }
        }
    }

    /// Handles one frame. Returns false = this connection should be dropped.
    /// On the relay link only peers admitted by the room token exist, so protocol errors just drop the frame, not the link; unauthenticated LAN connections are treated strictly.
    private func handle(_ frame: Data, on link: Link) -> Bool {
        if link.isRelay {
            if RelayControl.decodePresence(frame) != nil {
                // The controller left, or the relay swapped in its new connection (reconnect) → the old session is void (release keys / stop encoding);
                // the new connection will handshake again.
                if active?.link === link { endActiveSession() }
                return true
            }
            if RelayControl.decodeReject(frame) != nil {
                NSLog("[RemoteMac] Relay refused to let us join: room token mismatch (room code taken?)")
                relayWasRejected = true
                onRelayRejected?()
                return false
            }
        }
        guard let keys, let type = Handshake.type(of: frame) else { return link.isRelay }

        switch type {
        case .hello:
            // A LAN connection authenticates only once; on the relay link a reconnecting controller handshakes again.
            if !link.isRelay && active?.link === link { return true }
            guard let hs = HostHandshake(keys: keys, hello: frame) else { return link.isRelay }
            link.pending = hs
            link.conn.send(content: StreamFramer.frame(hs.challengeMessage), completion: .contentProcessed { _ in })
            return true
        case .confirm:
            guard let hs = link.pending else { return link.isRelay }
            link.pending = nil
            guard let session = hs.verifyConfirm(frame) else {
                NSLog("[RemoteMac] Controller pairing passphrase mismatch, refused")
                onAuthFailed?()
                return link.isRelay
            }
            activate(link, session)
            return true
        case .data:
            guard let current = active, current.link === link else { return link.isRelay }
            if let plain = current.session.open(frame) { dispatch(plain) }   // tampered/replayed → drop frame
            return true
        case .challenge:
            return link.isRelay
        }
    }

    /// Routes authenticated plaintext by magic: clipboard (ZKC1) / link feedback (ZKFB) / keyframe request (ZKKR) / input event.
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

    // MARK: - Send

    func send(_ packet: VideoFramePacket) {
        if sendFramed(packet.encode()) { videoPacer.didSend(pts: packet.pts) }
    }
    func send(_ packet: AudioPacket) { sendFramed(packet.encode()) }
    func sendClipboard(_ text: String) { sendFramed(ClipboardMessage.encode(text)) }

    /// Sends only to the **authenticated active session**; no session / not ready → drop (real-time stream, no retransmit). Callable from any thread.
    @discardableResult
    private func sendFramed(_ payload: Data) -> Bool {
        guard let current = active, case .ready = current.link.conn.state else { return false }
        return current.session.seal(payload) { sealed in
            current.link.conn.send(content: StreamFramer.frame(sealed), completion: .contentProcessed { _ in })
        }
    }
}
