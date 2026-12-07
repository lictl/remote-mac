import Network
import Foundation

/// Client-side connection (direct to the user-chosen host on the LAN / via the relay over WAN),
/// carrying protocol v2 (see SecureChannel.swift).
/// `HostBrowser` finds which hosts are on the LAN; this connects only to the chosen one (it no
/// longer probes other hosts one by one).
///
/// Handshake timing: on the LAN, HELLO is sent as soon as TCP is ready; over WAN, after the relay
/// reports "host online" (before that the peer is absent and anything sent is dropped).
/// If the handshake doesn't finish in time it retries with a fresh nonce (a slow relay link may
/// drop the CHALLENGE). Data flows only after a successful handshake.
final class ClientConnection {
    var onPacket: ((VideoFramePacket) -> Void)?
    var onAudioPacket: ((AudioPacket) -> Void)?
    var onClipboard: ((String) -> Void)?
    /// Relay reports whether the host is online. WAN mode only.
    var onPeerPresence: ((Bool) -> Void)?
    /// Connection status text (for the UI).
    var onStateChange: ((String) -> Void)?
    /// Transport ready (TCP connected to host/relay). Lets callers tell "can't connect" from "connected but no session".
    var onReady: (() -> Void)?
    /// **Authenticated** with the host and session established (input/video flow only after this).
    var onSessionReady: (() -> Void)?
    /// Authentication failed (passphrase mismatch / relay rejected the room token). The argument is a user-facing reason.
    var onAuthFailed: ((String) -> Void)?
    /// Connection closed/failed.
    var onDisconnect: (() -> Void)?

    // The state below is read/written only on the internal serial queue (except session, see below).
    private let queue = DispatchQueue(label: "icu.lucas.RemoteMac.client.conn")
    private var framer = StreamFramer()
    private var relayConfig: RelayConfig?
    private var keys: PairingKeys?
    private var handshake: ClientHandshake?
    private var peerPresent = false
    private static let handshakeRetry: TimeInterval = 3

    // MARK: - Attempt epoch (guards against late callbacks)
    //
    // Callbacks fire on the internal queue and callers then hop async to the main thread. If the
    // user cancels/reconnects meanwhile, already-queued old callbacks must not act on the new
    // attempt. So start/reconnect/stop bump `epoch` synchronously **on the calling thread** and set
    // `callbackEpoch` to the same value on the internal queue; callers read `callbackEpoch` in the
    // callback (on the internal queue), then on the main thread compare with `isCurrent(_:)` and
    // drop on mismatch.
    private let epochLock = NSLock()
    private var _epoch: UInt64 = 0
    /// Internal queue only: the attempt a callback belongs to when it fires.
    private(set) var callbackEpoch: UInt64 = 0

    private func bumpEpoch() -> UInt64 {
        epochLock.lock(); defer { epochLock.unlock() }
        _epoch &+= 1
        return _epoch
    }

    /// Whether this epoch is still the latest attempt (any thread).
    func isCurrent(_ epoch: UInt64) -> Bool {
        epochLock.lock(); defer { epochLock.unlock() }
        return epoch == _epoch
    }

    /// Current connection and authenticated session: written on the internal queue, also read from the main thread (sending input/clipboard). Lock-protected.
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

    // MARK: - Start/stop

    /// LAN: connect directly to the host the user picked in the list.
    func connect(to endpoint: NWEndpoint, keys: PairingKeys) {
        let epoch = bumpEpoch()
        queue.async { [weak self] in
            guard let self else { return }
            self.callbackEpoch = epoch
            self.keys = keys
            self.relayConfig = nil
            let old = self.connection
            self.resetLinkState()
            old?.cancel()
            self.onStateChange?(String(localized: "Connecting…"))
            self.connectLAN(to: endpoint)
        }
    }

    /// WAN: connect to the relay (also used when the remote code changes). Late callbacks from the old connection are ignored by identity mismatch.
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
            self.onStateChange?(String(localized: "Connecting to the relay (room \(config.room))…"))
            self.connectToRelay()
        }
    }

    /// Stops discovery/connection. Captures self **strongly** on purpose (see HostServer.stop).
    func stop() {
        let epoch = bumpEpoch()
        queue.async {
            self.callbackEpoch = epoch
            self.relayConfig = nil   // stop the WAN reconnect loop
            self.keys = nil
            let old = self.connection
            self.resetLinkState()
            old?.cancel()
        }
    }

    private func resetLinkState() {
        connection = nil
        session = nil
        handshake = nil
        peerPresent = false
        framer = StreamFramer()
    }

    // MARK: - Connect (internal queue)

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
                self.onStateChange?(String(localized: "Connected to the relay (room \(config.room))"))
                self.onReady?()
                self.receive(on: conn)
            case .failed, .cancelled:
                self.onStateChange?(String(localized: "Relay disconnected, reconnecting…"))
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

    private func connectLAN(to endpoint: NWEndpoint) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let conn = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, conn === self.connection else { return }
            switch state {
            case .ready:
                self.onStateChange?(String(localized: "Connected, verifying the pairing secret…"))
                self.onReady?()
                self.receive(on: conn)
                self.beginHandshake()
            case .failed, .cancelled:
                self.onStateChange?(String(localized: "Disconnected"))
                self.onDisconnect?()
                self.resetLinkState()
            default:
                break
            }
        }
        resetLinkState()
        connection = conn
        conn.start(queue: queue)
    }

    // MARK: - Handshake

    private func beginHandshake() {
        guard let keys, let conn = connection, session == nil else { return }
        let hs = ClientHandshake(keys: keys)
        handshake = hs
        conn.send(content: StreamFramer.frame(hs.helloMessage), completion: .contentProcessed { _ in })
        // Not done in time → retry with a fresh nonce (only if still the same attempt, same connection, and peer still present).
        queue.asyncAfter(deadline: .now() + Self.handshakeRetry) { [weak self] in
            guard let self, self.session == nil, self.connection === conn,
                  self.handshake?.nonceC == hs.nonceC,
                  self.relayConfig == nil || self.peerPresent else { return }
            self.beginHandshake()
        }
    }

    // MARK: - Receive

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, isComplete, error in
            // Handle callbacks for the current connection only (in-flight callbacks of the old connection arrive late after a room change/reconnect).
            guard let self, conn === self.connection else { return }
            if let data, !data.isEmpty {
                for frame in self.framer.append(data) {
                    self.handle(frame)
                    guard conn === self.connection else { return }   // handle may have disconnected
                }
            }
            if self.framer.poisoned {
                NSLog("[RemoteMac-Client] Bad frame length in receive stream, disconnecting")
                conn.cancel()
                return
            }
            if error == nil && !isComplete {
                self.receive(on: conn)
            } else {
                conn.cancel()   // stateUpdateHandler (.cancelled) does all cleanup/reconnect
            }
        }
    }

    private func handle(_ frame: Data) {
        if relayConfig != nil {
            if let present = RelayControl.decodePresence(frame) {
                peerPresent = present
                onPeerPresence?(present)
                // Drop the old session either way: presence=true may mean the relay swapped in a **new**
                // host connection (it reconnected and the relay displaced the old one). The new connection
                // has no session and must re-handshake, otherwise video freezes and input is dropped.
                session = nil
                handshake = nil
                if present { beginHandshake() }
                return
            }
            if RelayControl.decodeReject(frame) != nil {
                fail(String(localized: "The pairing secret doesn’t match the Host (or this room code is taken by another device)."))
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
                onStateChange?(String(localized: "Connected"))
                onSessionReady?()
            case .wrongSecret:
                fail(String(localized: "Wrong pairing secret. Check the pairing secret shown in the Host window."))
            case .stale, .malformed:
                break
            }
        case .data:
            if let plain = session?.open(frame) { route(plain) }   // tampered/replayed → drop frame
        default:
            break
        }
    }

    /// Auth failed: stop the reconnect loop and disconnect (wrong passphrase, reconnecting won't help), then notify callers.
    private func fail(_ reason: String) {
        relayConfig = nil
        keys = nil
        let old = connection
        resetLinkState()
        old?.cancel()
        onAuthFailed?(reason)
    }

    /// Dispatch on the 4-byte magic (ZKV1 = video, ZKA1 = audio, ZKC1 = clipboard).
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

    // MARK: - Send

    func send(_ event: InputEvent) { sendFramed(event.encode()) }
    func sendClipboard(_ text: String) { sendFramed(ClipboardMessage.encode(text)) }
    func sendFeedback(fps: Double) { sendFramed(FeedbackMessage.encode(fps: fps)) }
    func sendFrameAck(pts: Int64) { sendFramed(FrameAck.encode(pts: pts)) }

    /// Asks the host for a keyframe (ZKKR). **Rate-limited to 0.5s** so joining midway doesn't request once per undecodable frame. Callable from any thread.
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

    /// Sends only on an authenticated session; otherwise silently drops (input isn't retransmitted). Callable from any thread.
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
