import Network
import XCTest
@testable import RemoteMac

/// 真实套接字上的端到端测试(HostServer ↔ ClientConnection)。依赖 Bonjour / 本机 Python 中转,
/// 默认跳过以保持 CI 确定性。本地运行:
///   TEST_RUNNER_REMOTEMAC_NET_TESTS=1 xcodebuild test ...                       (局域网)
///   TEST_RUNNER_REMOTEMAC_RELAY_SCRIPT=/abs/path/server/remotemac-relay.py xcodebuild test ...  (外网中转)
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

    /// 用真实的 HostBrowser 等到名为 `name` 的被控端出现。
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

    // MARK: - 局域网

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
        XCTAssertEqual(found.name, name)   // 列表里显示的就是被控端广播的名字
        client.connect(to: found.endpoint, keys: PairingKeys(secret: secret))
        wait(for: [started, ready], timeout: 10)
        client.send(.key(keyCode: 0, down: true, modifiers: 0))
        host.sendClipboard("来自被控端")
        wait(for: [gotInput, gotClip], timeout: 5)

        // 视频帧 → 控制端回执 → Host 节流器出队并得到往返样本
        let gotVideo = expectation(description: "video")
        client.onPacket = { [client] p in client?.sendFrameAck(pts: p.pts); gotVideo.fulfill() }
        host.send(VideoFramePacket(pts: 4242, isKeyframe: true, parameterSets: [Data([1])], nalData: Data([2, 3])))
        wait(for: [gotVideo], timeout: 5)
        let acked = NSPredicate { _, _ in self.host.videoPacer.stats().lastRTT != nil }
        wait(for: [expectation(for: acked, evaluatedWith: nil)], timeout: 5)
        XCTAssertEqual(host.videoPacer.stats().inFlight, 0)

        // 会话结束 → Host 收到 onSessionEnded(上层据此释放按住的键)
        let ended = expectation(description: "ended")
        host.onSessionEnded = { ended.fulfill() }
        client.stop()
        wait(for: [ended], timeout: 5)
    }

    func test_lan_wrongSecret_rejected_noSession() throws {
        try requireLAN()
        makePair()
        let failed = expectation(description: "auth failed")
        host.onSessionStarted = { XCTFail("口令不符不应建立会话") }
        host.onInputEvent = { _ in XCTFail("未认证不应注入") }
        client.onAuthFailed = { _ in failed.fulfill() }
        client.onSessionReady = { XCTFail("不应认证成功") }
        let name = uniqueName()
        host.start(serviceName: name, keys: PairingKeys(secret: secret))
        client.connect(to: try discover(name).endpoint, keys: PairingKeys(secret: "wrong"))
        wait(for: [failed], timeout: 10)
        client.send(.key(keyCode: 0, down: true, modifiers: 0))   // 没有会话 → 必须被丢弃
        Thread.sleep(forTimeInterval: 0.5)
    }

    /// 已认证会话进行中,陌生连接(不知道口令)连进来乱发 → 现有会话不受影响(不会被顶掉)。
    func test_lan_strangerCannotEvictActiveSession() throws {
        try requireLAN()
        makePair()
        let started = expectation(description: "session")
        host.onSessionStarted = { started.fulfill() }
        let name = uniqueName()
        host.start(serviceName: name, keys: PairingKeys(secret: secret))
        client.connect(to: try discover(name).endpoint, keys: PairingKeys(secret: secret))
        wait(for: [started], timeout: 10)
        host.onSessionStarted = { XCTFail("陌生人不应建立会话") }
        host.onSessionEnded = { XCTFail("陌生人不应顶掉现有会话") }

        let port = try XCTUnwrap(host.lanPort)
        let stranger = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let strangerClosed = expectation(description: "stranger dropped")
        stranger.stateUpdateHandler = { state in
            switch state {
            case .ready:
                // 伪造握手:HELLO + 全零 CONFIRM,外加一条明文"输入事件"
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
        host.onInputEvent = { _ in XCTFail("陌生人的输入不应被注入") }
        stranger.start(queue: .global())
        wait(for: [strangerClosed], timeout: 5)
        stranger.cancel()

        // 合法会话仍然可用
        let stillWorks = expectation(description: "legit input")
        host.onInputEvent = { e in if e == .mouseButton(button: 0, down: false) { stillWorks.fulfill() } }
        client.send(.mouseButton(button: 0, down: false))
        wait(for: [stillWorks], timeout: 5)
        host.onSessionEnded = nil
    }

    /// 同网两台被控端(各自的口令):控制端选哪台就只连哪台;另一台不会收到任何认证尝试。
    func test_lan_twoHosts_connectsOnlyToChosenOne() throws {
        try requireLAN()
        let other = HostServer()
        defer { other.stop() }
        makePair()
        let secretB = PairingSecret.generate()
        let nameA = uniqueName(), nameB = uniqueName()
        other.onSessionStarted = { XCTFail("未选中的被控端不应建立会话") }
        other.onAuthFailed = { XCTFail("未选中的被控端不应收到认证尝试") }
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

    // MARK: - 外网中转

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
        // 等中转真正开始监听(Python 冷启动可能 >1s)。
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

        // 知道远控码但口令错的第二个控制端:被中转拒绝(ZKRX),且不能顶掉现有会话。
        host.onSessionEnded = { XCTFail("陌生人不应顶掉现有会话") }
        let intruder = ClientConnection()
        let rejected = expectation(description: "intruder rejected")
        intruder.onAuthFailed = { _ in rejected.fulfill() }
        intruder.onSessionReady = { XCTFail("口令错误不应认证成功") }
        intruder.reconnect(to: config, keys: PairingKeys(secret: "wrong"))
        wait(for: [rejected], timeout: 5)
        intruder.stop()

        let stillWorks = expectation(description: "legit input")
        host.onInputEvent = { if $0 == .scroll(dx: 3, dy: 4) { stillWorks.fulfill() } }
        client.send(.scroll(dx: 3, dy: 4))
        wait(for: [stillWorks], timeout: 5)
        host.onSessionEnded = nil
    }

    /// 被控端到中转的链路重建(中转顶掉它的旧连接,不发 presence=false)→ 控制端必须重新握手,
    /// 而不是带着旧会话冻住。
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
        host.startRelay(config, keys: keys)   // 新连接,中转顶掉旧的
        wait(for: [second], timeout: 10)

        let gotInput = expectation(description: "input on new session")
        host.onInputEvent = { if $0 == .scroll(dx: 5, dy: 6) { gotInput.fulfill() } }
        client.send(.scroll(dx: 5, dy: 6))
        wait(for: [gotInput], timeout: 5)
    }
}
