import Network
import XCTest
@testable import RemoteMac

/// End-to-end tests over real sockets (HostServer ↔ ClientConnection). They depend on Bonjour / a local Python relay,
/// so they are skipped by default to keep CI deterministic. To run locally:
///   TEST_RUNNER_REMOTEMAC_NET_TESTS=1 xcodebuild test ...                       (LAN)
///   TEST_RUNNER_REMOTEMAC_RELAY_SCRIPT=/abs/path/server/remotemac-relay.py xcodebuild test ...  (WAN relay)
final class NetworkIntegrationTests: XCTestCase {
    private let secret = PairingSecret.generate()
    private var host: HostServer!
    private var client: ClientConnection!
    private var relayProcess: Process?

    override func tearDown() {
        client?.stop(); host?.stop()
        relayProcess?.terminate()
        Thread.sleep(forTimeInterval: 0.3)
        super.tearDown()
    }

    private func requireLAN() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTEMAC_NET_TESTS"] == "1", "set REMOTEMAC_NET_TESTS=1")
    }

    private func makePair() {
        host = HostServer(); client = ClientConnection()
    }

    private var browsers: [HostBrowser] = []

    /// Uses a real HostBrowser to wait until the host named `name` appears.
    private func discover(_ name: String, timeout: TimeInterval = 10) throws -> DiscoveredHost {
        let browser = HostBrowser()
        browsers.append(browser)
        var found: DiscoveredHost?
        let seen = expectation(description: "discover \(name)")
        browser.onChange = { hosts in
            if found == nil, let h = hosts.first(where: { $0.name == name }) { found = h; seen.fulfill() }
        }
        browser.start()
        wait(for: [seen], timeout: timeout)
        browser.stop()
        return try XCTUnwrap(found)
    }

    private func uniqueName() -> String { "RemoteMac-Test-\(UUID().uuidString.prefix(6))" }

    // MARK: - LAN

    func test_lan_authenticatedSession_carriesInputBothWays() throws {
        try requireLAN()
        makePair()
        let started = expectation(description: "host session"), ready = expectation(description: "client session")
        let gotInput = expectation(description: "input"), gotClip = expectation(description: "clipboard")
        host.onSessionStarted = { started.fulfill() }
        host.onInputEvent = { e in if e == .key(keyCode: 0, down: true, modifiers: 0) { gotInput.fulfill() } }
        client.onSessionReady = { ready.fulfill() }
        client.onClipboard = { if $0 == "来自被控端" { gotClip.fulfill() } }
        let name = uniqueName(), hostID = UUID().uuidString
        host.start(serviceName: name, hostID: hostID, keys: PairingKeys(secret: secret))
        let found = try discover(name)
        XCTAssertEqual(found.name, name)   // the list shows the name the host advertises
        client.connect(to: found.endpoint, keys: PairingKeys(secret: secret))
        wait(for: [started, ready], timeout: 10)
        client.send(.key(keyCode: 0, down: true, modifiers: 0))
        host.sendClipboard("来自被控端")
        wait(for: [gotInput, gotClip], timeout: 5)

        // Video frame → client ack → the Host pacer dequeues it and gets an RTT sample
        let gotVideo = expectation(description: "video")
        client.onPacket = { [client] p in client?.sendFrameAck(pts: p.pts); gotVideo.fulfill() }
        host.send(VideoFramePacket(pts: 4242, isKeyframe: true, parameterSets: [Data([1])], nalData: Data([2, 3])))
        wait(for: [gotVideo], timeout: 5)
        let acked = NSPredicate { _, _ in self.host.videoPacer.stats().lastRTT != nil }
        wait(for: [expectation(for: acked, evaluatedWith: nil)], timeout: 5)
        XCTAssertEqual(host.videoPacer.stats().inFlight, 0)

        // Session end → the Host gets onSessionEnded (the upper layer uses it to release held keys)
        let ended = expectation(description: "ended")
        host.onSessionEnded = { ended.fulfill() }
        client.stop()
        wait(for: [ended], timeout: 5)
    }

    func test_lan_wrongSecret_rejected_noSession() throws {
        try requireLAN()
        makePair()
        let failed = expectation(description: "auth failed")
        host.onSessionStarted = { XCTFail("a passphrase mismatch must not establish a session") }
        host.onInputEvent = { _ in XCTFail("unauthenticated input must not be injected") }
        client.onAuthFailed = { _ in failed.fulfill() }
        client.onSessionReady = { XCTFail("must not authenticate") }
        let name = uniqueName()
        host.start(serviceName: name, keys: PairingKeys(secret: secret))
        client.connect(to: try discover(name).endpoint, keys: PairingKeys(secret: "wrong"))
        wait(for: [failed], timeout: 10)
        client.send(.key(keyCode: 0, down: true, modifiers: 0))   // no session → must be dropped
        Thread.sleep(forTimeInterval: 0.5)
    }

    /// While an authenticated session is active, a stranger (without the passphrase) connects and sends junk → the existing session is unaffected (not evicted).
    func test_lan_strangerCannotEvictActiveSession() throws {
        try requireLAN()
        makePair()
        let started = expectation(description: "session")
        host.onSessionStarted = { started.fulfill() }
        let name = uniqueName()
        host.start(serviceName: name, keys: PairingKeys(secret: secret))
        client.connect(to: try discover(name).endpoint, keys: PairingKeys(secret: secret))
        wait(for: [started], timeout: 10)
        host.onSessionStarted = { XCTFail("a stranger must not establish a session") }
        host.onSessionEnded = { XCTFail("a stranger must not evict the existing session") }

        let port = try XCTUnwrap(host.lanPort)
        let stranger = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let strangerClosed = expectation(description: "stranger dropped")
        stranger.stateUpdateHandler = { state in
            switch state {
            case .ready:
                // Forged handshake: HELLO + all-zero CONFIRM, plus a plaintext "input event"
                var junk = StreamFramer.frame(ClientHandshake(keys: PairingKeys(secret: "guess")).helloMessage)
                junk.append(StreamFramer.frame(Data([WireType.confirm.rawValue] + [UInt8](repeating: 0, count: 32))))
                junk.append(StreamFramer.frame(InputEvent.key(keyCode: 0, down: true, modifiers: 0).encode()))
                stranger.send(content: junk, completion: .contentProcessed { _ in })
                stranger.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { _, _, done, err in
                    if done || err != nil { strangerClosed.fulfill() }
                    else { stranger.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { _, _, _, _ in strangerClosed.fulfill() } }
                }
            case .failed, .cancelled: break
            default: break
            }
        }
        host.onInputEvent = { _ in XCTFail("a stranger's input must not be injected") }
        stranger.start(queue: .global())
        wait(for: [strangerClosed], timeout: 5)
        stranger.cancel()

        // The legitimate session still works
        let stillWorks = expectation(description: "legit input")
        host.onInputEvent = { e in if e == .mouseButton(button: 0, down: false) { stillWorks.fulfill() } }
        client.send(.mouseButton(button: 0, down: false))
        wait(for: [stillWorks], timeout: 5)
        host.onSessionEnded = nil
    }

    /// Two hosts on the same network (each with its own passphrase): the client connects only to the one chosen; the other gets no authentication attempt.
    func test_lan_twoHosts_connectsOnlyToChosenOne() throws {
        try requireLAN()
        let other = HostServer()
        defer { other.stop() }
        makePair()
        let secretB = PairingSecret.generate()
        let nameA = uniqueName(), nameB = uniqueName()
        other.onSessionStarted = { XCTFail("the unchosen host must not establish a session") }
        other.onAuthFailed = { XCTFail("the unchosen host must not receive an authentication attempt") }
        other.start(serviceName: nameA, hostID: UUID().uuidString, keys: PairingKeys(secret: secret))
        let started = expectation(description: "chosen host session")
        host.onSessionStarted = { started.fulfill() }
        host.start(serviceName: nameB, hostID: UUID().uuidString, keys: PairingKeys(secret: secretB))

        let a = try discover(nameA), b = try discover(nameB)
        XCTAssertNotEqual(a.id, b.id)
        client.connect(to: b.endpoint, keys: PairingKeys(secret: secretB))
        wait(for: [started], timeout: 10)
        Thread.sleep(forTimeInterval: 0.5)
    }

    // MARK: - WAN relay

    private func startRelay() throws -> UInt16 {
        let script = try XCTUnwrap(ProcessInfo.processInfo.environment["REMOTEMAC_RELAY_SCRIPT"],
                                   "set REMOTEMAC_RELAY_SCRIPT=/abs/path/server/remotemac-relay.py")
        let port = UInt16.random(in: 20000...40000)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", "-I", script, String(port)]
        if let log = ProcessInfo.processInfo.environment["REMOTEMAC_RELAY_LOG"] {
            FileManager.default.createFile(atPath: log, contents: nil)
            p.standardError = FileHandle(forWritingAtPath: log)
        } else {
            p.standardError = FileHandle.nullDevice
        }
        try p.run()
        relayProcess = p
        // Wait until the relay is actually listening (Python cold start can take > 1s).
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if Self.canConnect(port: port) { return port }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw XCTSkip("relay did not start listening on \(port)")
    }

    private static func canConnect(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    func test_relay_sessionAndWrongSecretRejected() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTEMAC_RELAY_SCRIPT"] != nil, "set REMOTEMAC_RELAY_SCRIPT")
        let port = try startRelay()
        let config = RelayConfig(host: "127.0.0.1", port: port, room: RoomCode.generate())
        makePair()
        let started = expectation(description: "host session"), ready = expectation(description: "client session")
        let gotInput = expectation(description: "input")
        host.onSessionStarted = { started.fulfill() }
        host.onInputEvent = { if $0 == .scroll(dx: 1, dy: 2) { gotInput.fulfill() } }
        client.onSessionReady = { ready.fulfill() }
        host.startRelay(config, keys: PairingKeys(secret: secret))
        Thread.sleep(forTimeInterval: 0.3)
        client.reconnect(to: config, keys: PairingKeys(secret: secret))
        wait(for: [started, ready], timeout: 10)
        client.send(.scroll(dx: 1, dy: 2))
        wait(for: [gotInput], timeout: 5)

        // A second client that knows the remote code but has the wrong passphrase: rejected by the relay (ZKRX), and can't evict the existing session.
        host.onSessionEnded = { XCTFail("a stranger must not evict the existing session") }
        let intruder = ClientConnection()
        let rejected = expectation(description: "intruder rejected")
        intruder.onAuthFailed = { _ in rejected.fulfill() }
        intruder.onSessionReady = { XCTFail("a wrong passphrase must not authenticate") }
        intruder.reconnect(to: config, keys: PairingKeys(secret: "wrong"))
        wait(for: [rejected], timeout: 5)
        intruder.stop()

        let stillWorks = expectation(description: "legit input")
        host.onInputEvent = { if $0 == .scroll(dx: 3, dy: 4) { stillWorks.fulfill() } }
        client.send(.scroll(dx: 3, dy: 4))
        wait(for: [stillWorks], timeout: 5)
        host.onSessionEnded = nil
    }

    /// The host's link to the relay is rebuilt (the relay evicts its old connection without sending presence=false) → the client must re-handshake
    /// instead of freezing on the old session.
    func test_relay_hostReconnect_clientRehandshakes() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTEMAC_RELAY_SCRIPT"] != nil, "set REMOTEMAC_RELAY_SCRIPT")
        let port = try startRelay()
        let config = RelayConfig(host: "127.0.0.1", port: port, room: RoomCode.generate())
        let keys = PairingKeys(secret: secret)
        makePair()
        let first = expectation(description: "first session")
        client.onSessionReady = { first.fulfill() }
        host.startRelay(config, keys: keys)
        Thread.sleep(forTimeInterval: 0.3)
        client.reconnect(to: config, keys: keys)
        wait(for: [first], timeout: 10)

        let second = expectation(description: "re-handshake after host link replaced")
        client.onSessionReady = { second.fulfill() }
        host.startRelay(config, keys: keys)   // new connection; the relay evicts the old one
        wait(for: [second], timeout: 10)

        let gotInput = expectation(description: "input on new session")
        host.onInputEvent = { if $0 == .scroll(dx: 5, dy: 6) { gotInput.fulfill() } }
        client.send(.scroll(dx: 5, dy: 6))
        wait(for: [gotInput], timeout: 5)
    }
}
