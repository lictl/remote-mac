import AppKit
import CoreMedia
import CoreVideo

/// Host(被控端)控制器。**小窗口**:只显示远控码 + 「允许远程控制」开关 + 一行连接状态。
/// 不再做本地预览镜像(看自己屏幕没意义,且省去"自己解码自己"的 CPU)。
/// 后台持续:抓屏 → HEVC 编码 →(外网端到端加密)推送给控制端。
///
/// 单 app 架构下由顶层 `AppDelegate`(角色选择)在选「被控端」后 `start()`;非 NSApplicationDelegate。
final class HostController: NSObject {
    private var window: NSWindow!
    private let capture = ScreenCaptureEngine()
    private let encoder = HEVCEncoder()
    private let server = HostServer()
    private let injector = EventInjector()
    /// 音频打包:默认 AAC 压缩(省外网带宽);`REMOTEMAC_AUDIO_PCM=1` 退回未压缩 Float32(兜底)。
    private let audioPacker = AudioPacker(useAAC: ProcessInfo.processInfo.environment["REMOTEMAC_AUDIO_PCM"] != "1")
    /// 防空闲休眠:Host 作为远控被控端必须常醒(详见 SleepInhibitor)。整个运行期持有。
    private let sleepInhibitor = SleepInhibitor()
    /// 剪贴板双向同步(纯文本)。
    private let clipboardSync = ClipboardSync()
    /// 自适应码率(opt-in:REMOTEMAC_ADAPTIVE=1)。nil=固定码率。
    private var adaptive: AdaptiveBitrateController?
    private let frameCountLock = NSLock()
    private var sentFrameCount = 0
    private var lastFeedbackUptime = ProcessInfo.processInfo.systemUptime

    private var captionLabel: NSTextField!
    private var codeLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var enableButton: NSButton!
    private var refreshButton: NSButton!
    private var copyHint: NSTextField!
    private var copyHintReset: DispatchWorkItem?
    private var secretCaption: NSTextField!
    private var secretLabel: NSTextField!
    private var regenerateButton: NSButton!
    private var secretCaptionReset: DispatchWorkItem?
    /// 顶层 AppDelegate 注入:点「切换角色」时停掉本端、回到角色选择窗。
    var onSwitchRole: (() -> Void)?
    /// 菜单栏图标 + 菜单(被控端常驻入口)。
    private var statusBar: HostStatusBar?
    private let permissionGuide = PermissionGuideController()
    /// 菜单顶部的临时告警(如远控码被占用),随状态行提示一起过期。
    private var menuNotice: String?
    /// 权限未齐时定期复查(用户可能在系统设置里打开了开关),齐了就停。
    private var permissionWatch: Timer?

    /// 当前远控码(动态生成、**持久化**:不每次启动都换,重启沿用上次;只在点「刷新」时换)。
    private var currentRoom = ""
    /// 持久化远控码的 UserDefaults 键(域=bundle id icu.lucas.RemoteMac)。
    private static let savedRoomKey = "remotemac.hostRoom"
    /// 外网中转配置(若有)。决定服务走中转还是局域网,以及展示的远控码。
    private var relayConfig: RelayConfig?
    /// 配对口令(协议 v2 必需,局域网/外网通用)。配置优先;否则钥匙串里首次运行自动生成的那个。
    private var pairingSecret = ""
    /// 口令来自配置(REMOTEMAC_SECRET / relay.conf)→ 不在窗口里展示、也不允许重新生成。
    private var secretFromConfig = false
    private var pairingKeys: PairingKeys { PairingKeys(secret: pairingSecret) }
    /// 是否允许被远程控制(开关)。关 → 停止服务,中转上无 Host 在场,连不上。
    private var serving = true
    private var clientConnected = false
    /// 「对端在场」镜像(= serving && clientConnected),供捕获/编码回调线程读 ——
    /// 无人观看时跳过 HEVC/AAC 编码(发送端反正会丢),常驻被控端不再空耗 CPU/电。
    /// 主线程写(refreshStatus)、捕获线程读,锁保护。
    private let peerActiveLock = NSLock()
    private var _peerActive = false
    private var isPeerActive: Bool {
        peerActiveLock.lock(); defer { peerActiveLock.unlock() }; return _peerActive
    }
    private func setPeerActive(_ v: Bool) {
        peerActiveLock.lock()
        let was = _peerActive
        _peerActive = v
        peerActiveLock.unlock()
        // 新观看者上线:下一帧直接编关键帧——活动画面下不用等关键帧间隔(~1s)/静止重发(0.5s),立即出图。
        if v && !was { setForceKeyframeNext() }
    }

    /// 「下一帧强制关键帧」标记 —— Client 的 ZKKR 请求 / 新观看者上线 / 捕获恢复都置它,
    /// 捕获回调编码时消费(置位/消费分别在网络与捕获线程,锁保护)。幂等:多次置位只多编一个关键帧。
    private let keyframeFlagLock = NSLock()
    private var _forceKeyframeNext = false
    private func setForceKeyframeNext() {
        keyframeFlagLock.lock(); _forceKeyframeNext = true; keyframeFlagLock.unlock()
    }
    private func consumeForceKeyframe() -> Bool {
        keyframeFlagLock.lock(); defer { keyframeFlagLock.unlock() }
        let v = _forceKeyframeNext; _forceKeyframeNext = false; return v
    }

    // MARK: - 按需录屏 + 捕获自愈
    //
    // **只在有已认证的控制端时录屏**:没人看时不开 ScreenCaptureKit,菜单栏的"正在录屏"指示也就不会常亮。
    // 控制端连上 → 立即启动捕获(首帧强制关键帧);断开 → 宽限 `captureIdleGrace` 秒后停止
    // (宽限内重连/重新握手不必反复开关录屏)。
    //
    // 状态机保证**同一时刻至多一个启动在途**:SCStream 启动是异步的,若在途时又发起一次,
    // 两次完成回调会互相覆盖引擎里的 stream 引用,泄漏出一条停不掉的录屏流(指示灯常亮)。
    // 运行中死掉(显示器深睡、登出、SCK 故障)走 onError → 仍需要时按退避自动重启。

    private enum CaptureState { case idle, starting, running }
    private var captureState = CaptureState.idle
    /// 是否需要录屏(= 有控制端,或处于断开后的宽限期内)。主线程读写。
    private var captureWanted = false
    private var captureStopWork: DispatchWorkItem?
    private static let captureIdleGrace: TimeInterval = 5
    /// 捕获重启的指数退避(秒)。成功后复位;上限 30s。
    private var captureBackoff: TimeInterval = 1

    /// 由 refreshStatus 在"有/无控制端"变化时调用(主线程)。
    private func updateCaptureDemand(active: Bool) {
        if active {
            captureStopWork?.cancel(); captureStopWork = nil
            guard !captureWanted else { return }
            captureWanted = true
            captureBackoff = 1
            startCaptureIfNeeded()
        } else if captureWanted, captureStopWork == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.captureStopWork = nil
                self.captureWanted = false
                self.stopCaptureIfRunning()
                NSLog("[RemoteMac] 无控制端,已停止屏幕录制")
            }
            captureStopWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.captureIdleGrace, execute: work)
        }
    }

    private func startCaptureIfNeeded() {
        guard captureWanted, captureState == .idle else { return }
        // 未授权屏幕录制时不去碰 ScreenCaptureKit(否则每次重试都可能触发系统弹窗);
        // 授权在权限引导里完成,通常要重启进程才生效——这里低频复查即可。
        guard HostPermission.screenRecording.status == .granted else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.startCaptureIfNeeded() }
            return
        }
        captureState = .starting
        capture.start { [weak self] error in
            guard let self else { return }
            if let error {
                self.captureState = .idle
                NSLog("[RemoteMac] 启动捕获失败,稍后重试: \(error)")
                self.scheduleCaptureRestart()
                return
            }
            self.captureState = .running
            // 启动在途期间控制端已走(宽限也过了)→ 立即拆掉,不留幽灵录屏。
            guard self.captureWanted else { self.stopCaptureIfRunning(); return }
            self.captureBackoff = 1
            self.setForceKeyframeNext()   // 第一帧就是关键帧,控制端立即出画面
            NSLog("[RemoteMac] 屏幕录制已启动")
        }
    }

    /// 停止正在运行的捕获。启动在途时不动:其完成回调会看到 captureWanted=false 并自行拆掉。
    private func stopCaptureIfRunning() {
        guard captureState == .running else { return }
        capture.stop()
        captureState = .idle
    }

    /// 按当前退避调度一次重启(主线程调);届时仍需要才真的启动。
    private func scheduleCaptureRestart() {
        guard captureWanted else { return }
        let delay = captureBackoff
        captureBackoff = min(captureBackoff * 2, 30)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.startCaptureIfNeeded() }
    }

    /// 启动被控端(由顶层 AppDelegate 调用)。
    /// `showWindow`:用户刚选了被控端 → 弹出窗口;开机自启/记住的角色 → 静默,只在菜单栏出现。
    /// 无论哪种,必需权限没齐都会弹权限引导。
    func start(showWindow: Bool) {
        loadPairingSecret()
        let w: CGFloat = 360, h: CGFloat = 300
        let leftX: CGFloat = 22                 // 统一左边距;所有内容与「切换角色」左对齐
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = String(localized: "RemoteMac — Host")
        // 🔴 必须置 false:被控端关窗后常驻(Dock 可唤回)。默认 true 会在关窗时释放 window,
        // 之后 showWindow() 访问已释放的 window → objc_retain 野指针崩溃。
        window.isReleasedWhenClosed = false
        guard let content = window.contentView else { return }

        // ‹ 切换角色(左上角,左缘与下方内容精确对齐)
        let back = makeLinkLabel(String(localized: "‹ Switch role"), target: self, action: #selector(switchRoleTapped))
        back.frame = NSRect(x: leftX, y: h - 32, width: 110, height: 18)
        content.addSubview(back)

        // 权限设置…(右上角)
        let perms = makeLinkLabel(String(localized: "Permissions…"), target: self, action: #selector(showPermissionGuide))
        perms.alignment = .right
        perms.frame = NSRect(x: w - leftX - 110, y: h - 32, width: 110, height: 18)
        content.addSubview(perms)

        // "远控码" / "局域网模式" 标题(左)
        captionLabel = NSTextField(labelWithString: String(localized: "Room code"))
        captionLabel.font = .systemFont(ofSize: 12, weight: .medium)
        captionLabel.textColor = .secondaryLabelColor
        captionLabel.alignment = .left
        captionLabel.frame = NSRect(x: leftX, y: h - 64, width: w - leftX * 2, height: 15)
        content.addSubview(captionLabel)

        // 远控码大字(左,点击复制)
        codeLabel = NSTextField(labelWithString: "—")
        codeLabel.font = .monospacedSystemFont(ofSize: 32, weight: .bold)
        codeLabel.alignment = .left
        codeLabel.frame = NSRect(x: leftX, y: h - 106, width: 214, height: 38)
        codeLabel.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(copyCode)))
        content.addSubview(codeLabel)

        // 刷新远控码(放在远控码右侧,占用横向空间,不挤成一列)
        refreshButton = NSButton(title: String(localized: "↻ Refresh"), target: self, action: #selector(refreshCode))
        refreshButton.bezelStyle = .rounded
        refreshButton.controlSize = .small
        refreshButton.sizeToFit()
        let rbw = max(refreshButton.frame.width, 72)
        refreshButton.frame = NSRect(x: w - leftX - rbw, y: h - 100, width: rbw, height: 26)
        content.addSubview(refreshButton)

        // 复制提示 / 反馈(左,在远控码下方)
        copyHint = NSTextField(labelWithString: String(localized: "Click the room code to copy it"))
        copyHint.font = .systemFont(ofSize: 11)
        copyHint.textColor = .tertiaryLabelColor
        copyHint.alignment = .left
        copyHint.frame = NSRect(x: leftX, y: h - 128, width: 220, height: 14)
        content.addSubview(copyHint)

        // 配对口令(控制端首次连接时粘贴一次;点击复制)+ 重新生成
        secretCaption = NSTextField(labelWithString: String(localized: "Pairing secret (enter it on the Controller the first time)"))
        secretCaption.font = .systemFont(ofSize: 12, weight: .medium)
        secretCaption.textColor = .secondaryLabelColor
        secretCaption.alignment = .left
        secretCaption.lineBreakMode = .byTruncatingTail
        secretCaption.frame = NSRect(x: leftX, y: h - 162, width: w - leftX * 2, height: 15)
        content.addSubview(secretCaption)

        secretLabel = NSTextField(labelWithString: "")
        secretLabel.font = .monospacedSystemFont(ofSize: 14, weight: .semibold)
        secretLabel.alignment = .left
        secretLabel.frame = NSRect(x: leftX, y: h - 188, width: 236, height: 20)
        secretLabel.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(copySecret)))
        content.addSubview(secretLabel)

        regenerateButton = NSButton(title: String(localized: "Regenerate"), target: self, action: #selector(regenerateSecret))
        regenerateButton.bezelStyle = .rounded
        regenerateButton.controlSize = .small
        regenerateButton.sizeToFit()
        let gbw = max(regenerateButton.frame.width, 72)
        regenerateButton.frame = NSRect(x: w - leftX - gbw, y: h - 190, width: gbw, height: 24)
        content.addSubview(regenerateButton)
        updateSecretDisplay()

        // 允许远程控制开关(左)
        enableButton = NSButton(checkboxWithTitle: String(localized: "Allow remote control"), target: self, action: #selector(toggleServing(_:)))
        enableButton.state = .on
        enableButton.sizeToFit()
        enableButton.frame = NSRect(x: leftX, y: 56, width: enableButton.frame.width, height: 20)
        content.addSubview(enableButton)

        // 连接状态(左,带圆点)
        // 两行:英文的提示句(中转拒绝 / 口令不符等)单行放不下。
        statusLabel = NSTextField(wrappingLabelWithString: String(localized: "○ Waiting for a connection"))
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .left
        statusLabel.isSelectable = false
        statusLabel.maximumNumberOfLines = 2
        statusLabel.frame = NSRect(x: leftX, y: 12, width: w - leftX * 2, height: 32)
        content.addSubview(statusLabel)

        window.center()
        // 辅助功能/屏幕录制的申请统一由权限引导负责(不再启动即弹系统对话框)。
        // 远控常驻:阻止系统/显示器空闲休眠(否则人在外面时 Studio 睡了连不上、捕获停帧)。
        sleepInhibitor.begin(reason: "RemoteMac: Host service running")

        // "控制端已连接" = 已通过配对口令认证的会话(局域网/外网同一语义;只连上 TCP/中转不算)。
        server.onSessionStarted = { [weak self] in
            DispatchQueue.main.async { self?.clientConnected = true; self?.refreshStatus() }
        }
        // 会话结束:先在服务队列上(与注入同线程)把按住的键/鼠标键抬起,再更新状态。
        // 强持有 injector:切换角色/退出时本控制器可能已释放,释放按键这一步不能被跳过。
        server.onSessionEnded = { [weak self, injector] in
            injector.releaseAll()
            DispatchQueue.main.async { self?.clientConnected = false; self?.refreshStatus() }
        }
        server.onRelayRejected = { [weak self] in
            DispatchQueue.main.async { self?.showStatusNotice(String(localized: "⚠️ Relay refused: this room code is taken. Click “Refresh” to get a new one.")) }
        }
        server.onAuthFailed = { [weak self] in
            DispatchQueue.main.async { self?.showStatusNotice(String(localized: "⚠️ A device tried to connect with the wrong pairing secret and was refused")) }
        }
        // 反向通道:已认证会话的输入事件 → 注入(在服务队列上;CGEventPost 线程安全)。
        server.onInputEvent = { [weak self] event in self?.injector.inject(event) }

        // 剪贴板双向同步:本机(Studio)复制 → 推给控制端;收到控制端的 → 写入本机(NSPasteboard 须主线程)。
        server.onClipboard = { [weak self] text in
            DispatchQueue.main.async { self?.clipboardSync.applyRemote(text) }
        }
        clipboardSync.onLocalChange = { [weak self] text in self?.server.sendClipboard(text) }
        clipboardSync.start()

        // 自适应码率:Client 每秒上报收帧 fps → 比对本机发帧 fps → 调码率(主线程处理)。
        server.onFeedback = { [weak self] clientFps in
            DispatchQueue.main.async { self?.handleFeedback(clientFps: clientFps) }
        }

        // Client 解不出画面时请求关键帧(ZKKR)→ 下一帧强制 IDR(标记线程安全,无需切主线程)。
        server.onKeyframeRequest = { [weak self] in self?.setForceKeyframeNext() }

        // 外网模式(设了 REMOTEMAC_RELAY+REMOTEMAC_ROOM)→ 出站连中转;否则走局域网 Bonjour。
        if let relay = RelayConfig.load() {
            relayConfig = relay
            NSLog("[RemoteMac] Host 外网模式 → 中转 %@:%d(端到端加密)", relay.host, Int(relay.port))
            // 外网画质(可用 env 调,免重编;改完重启 Host 生效)——默认**原画分辨率 + 7Mbps**(清晰与跟手的折中)。
            //   REMOTEMAC_WAN_MAXDIM   分辨率长边上限,0/不设 = 原画;弱网想省流可设 1920/1440
            //   REMOTEMAC_WAN_BITRATE  码率 bps(默认 7_000_000);还卡就调低(5000000/4000000),想更清且链路扛得住就调高
            //   REMOTEMAC_WAN_KEYFRAME 关键帧间隔帧(默认 60)
            // ⚠️ 取舍:码率是延迟的主因——越高越清晰但越吃带宽,塞满链路会 bufferbloat 拖慢一切(含输入)。
            //    分辨率几乎不影响延迟,只影响"同码率下的清晰度"。编码器有 DataRateLimits(1.5x)硬上限 + 中转慢链路丢帧兜底。
            let env = ProcessInfo.processInfo.environment
            let wanBitrate = env["REMOTEMAC_WAN_BITRATE"].flatMap { Int($0) } ?? 7_000_000
            let wanMaxDim = env["REMOTEMAC_WAN_MAXDIM"].flatMap { Int($0) } ?? 0
            let wanKey = env["REMOTEMAC_WAN_KEYFRAME"].flatMap { Int($0) } ?? 60
            encoder.bitRate = wanBitrate
            encoder.maxKeyFrameInterval = wanKey
            capture.maxDimension = wanMaxDim > 0 ? wanMaxDim : nil   // 0 = 原画分辨率(不降采样)
            NSLog("[RemoteMac] 外网画质:%@ + %dMbps", wanMaxDim > 0 ? "长边\(wanMaxDim)" : "原画分辨率", wanBitrate / 1_000_000)
            // 自适应码率(opt-in)。默认 ceiling=起始码率(保护式,只在拥塞时降、不向上探测=无振荡);
            // 设 REMOTEMAC_WAN_BITRATE_MAX 才允许网好时向上升到该上限。
            if env["REMOTEMAC_ADAPTIVE"] == "1" {
                let floor = env["REMOTEMAC_WAN_BITRATE_MIN"].flatMap { Int($0) } ?? 2_000_000
                let ceiling = env["REMOTEMAC_WAN_BITRATE_MAX"].flatMap { Int($0) } ?? wanBitrate
                adaptive = AdaptiveBitrateController(start: wanBitrate, floor: floor, ceiling: ceiling)
                NSLog("[RemoteMac] 自适应码率开启:起始%dM 下限%dM 上限%dM", wanBitrate/1_000_000, floor/1_000_000, ceiling/1_000_000)
            }
            // 远控码:REMOTEMAC_ROOM 设了则用固定码(测试/常驻);否则**持久化**——
            // 沿用上次保存的码(重启不变),首次运行才随机生成并存下。点「刷新」才换。
            if !relay.room.isEmpty {
                currentRoom = relay.room
            } else {
                currentRoom = UserDefaults.standard.string(forKey: Self.savedRoomKey) ?? RoomCode.generate()
                UserDefaults.standard.set(currentRoom, forKey: Self.savedRoomKey)
            }
            relayConfig = relay.with(room: currentRoom)
            captionLabel.stringValue = String(localized: "Room code")
            codeLabel.stringValue = currentRoom
        } else {
            captionLabel.stringValue = String(localized: "Local network · encrypted")
            codeLabel.font = .systemFont(ofSize: 17, weight: .medium)
            codeLabel.stringValue = HostIdentity.displayName   // 控制端列表里显示的就是这个名字
            refreshButton.isHidden = true   // 局域网无远控码,藏刷新
            copyHint.isHidden = true        // 无码可复制
        }
        applyServing()   // 按开关(默认开)启动服务

        // 编码侧:NV12 像素缓冲 → HEVC → VideoFramePacket → 推送。回调在捕获队列。
        // 无人观看(isPeerActive=false)时直接跳过编码——发送端本来就会丢,编了纯属白耗 CPU。
        // 控制端一连上,常规帧/静止重发(≤0.5s,强制关键帧)立即恢复出画面。
        // 链路在排队(帧回执迟迟不回)→ 跳过编码这一帧:不往发送缓冲里继续堆,画面延迟不累积。
        capture.onSampleBuffer = { [weak self] sampleBuffer in
            guard let self, self.isPeerActive, !self.server.shouldSkipVideoFrame(),
                  let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            self.encoder.encode(pb, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                forceKeyframe: self.consumeForceKeyframe())
        }
        // 屏幕静止时低频重发最后一帧(强制关键帧):静止画面/新连入也能立刻看到,不必等用户去动一下。
        // 与 onSampleBuffer 同在捕获队列上串行调用,编码 PTS 仍单调(host 时钟)。
        capture.onIdleResend = { [weak self] pb, pts in
            guard let self, self.isPeerActive, !self.server.shouldSkipVideoFrame() else { return }
            self.encoder.encode(pb, pts: pts, forceKeyframe: true)
        }
        // 排队解除后立刻补上最新画面(普通 P 帧即可,参考链没断)。
        capture.onRedeliver = { [weak self] pb, pts in
            guard let self, self.isPeerActive else { return }
            self.encoder.encode(pb, pts: pts, forceKeyframe: self.consumeForceKeyframe())
        }
        server.onVideoBacklogCleared = { [weak self] in self?.capture.redeliverLastFrame() }
        startLatencyLog()
        // 捕获中途死掉(显示器深睡/登出/SCK 故障)→ 拆干净后按退避自动恢复,不能让被控端永久黑屏。
        capture.onError = { [weak self] error in
            NSLog("[RemoteMac] 捕获中断,将自动恢复: \(error)")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.captureState == .running else { return }
                self.capture.stop()
                self.captureState = .idle
                self.scheduleCaptureRestart()   // 仍有控制端才会重启
            }
        }

        // 音频侧:系统音频帧 → (AAC/PCM)AudioPacket → 经同一连接推给 Client(回调在捕获音频队列,线程安全)。
        // 一帧经 AAC 编码可能产出 0..N 个包(每包 1024 样本),逐个发送。无人观看时同样跳过。
        capture.onAudioSampleBuffer = { [weak self] sampleBuffer in
            guard let self, self.isPeerActive else { return }
            for packet in self.audioPacker.pack(sampleBuffer) { self.server.send(packet) }
        }

        // 发送侧:每帧推给 Client(无连接时 HostServer 内部丢弃)。不再本地解码预览。
        // 自适应码率开启时顺手计发帧数(供 handleFeedback 算本机发帧 fps)。
        encoder.onPacket = { [weak self] packet in
            guard let self else { return }
            self.server.send(packet)
            if self.adaptive != nil {
                self.frameCountLock.lock(); self.sentFrameCount += 1; self.frameCountLock.unlock()
            }
        }

        // 不在这里启动录屏:等控制端连上(refreshStatus → updateCaptureDemand)。

        installStatusBar()
        permissionGuide.onDone = { [weak self] launchAtLogin in
            AppLifecycle.setLaunchAtLogin(launchAtLogin)
            self?.refreshStatus()
            self?.showWindow()
        }
        if !HostPermission.requiredGranted {
            permissionGuide.show()
            watchPermissions()
        } else if showWindow || AppLifecycle.permissionGuidePending {
            // 为授权而重启回来、且权限已齐 → 弹窗口作为"完成"反馈
            AppLifecycle.permissionGuidePending = false
            self.showWindow()
        }
        refreshStatus()
    }

    // MARK: - 时延统计

    private var latencyLogTimer: Timer?
    private var lastSkipped = 0

    /// 有控制端时每 5s 记一行实测视频往返(帧发出 → 控制端回执)与跳帧数,便于排查"画面跟手"问题。
    private func startLatencyLog() {
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.isPeerActive else { return }
            let s = self.server.videoPacer.stats()
            let ms = { (v: Double?) in v.map { String(format: "%.0f", $0 * 1000) } ?? "—" }
            NSLog("[RemoteMac][latency] 视频往返 最小 %@ms / 最近 %@ms,在途 %d 帧,5s 内跳过编码 %d 帧",
                  ms(s.minRTT), ms(s.lastRTT), s.inFlight, s.skipped - self.lastSkipped)
            self.lastSkipped = s.skipped
        }
        RunLoop.main.add(t, forMode: .common)
        latencyLogTimer = t
    }

    // MARK: - 菜单栏 / 权限

    private func installStatusBar() {
        statusBar = HostStatusBar(
            state: { [unowned self] in
                HostStatusBar.State(
                    serving: self.serving,
                    connected: self.clientConnected,
                    roomCode: self.relayConfig != nil ? self.currentRoom : nil,
                    canCopySecret: !self.secretFromConfig && self.hasPairingSecret,
                    permissionsReady: HostPermission.requiredGranted,
                    launchAtLogin: AppLifecycle.loginItemState,
                    notice: self.menuNotice)
            },
            actions: HostStatusBar.Actions(
                copyRoomCode: { [weak self] in self?.copyCode() },
                copySecret: { [weak self] in self?.copySecret() },
                toggleServing: { [weak self] in
                    guard let self else { return }
                    self.serving.toggle()
                    self.enableButton.state = self.serving ? .on : .off
                    self.applyServing()
                },
                refreshRoomCode: { [weak self] in self?.refreshCode() },
                regenerateSecret: { [weak self] in self?.regenerateSecret() },
                showPermissions: { [weak self] in self?.showPermissionGuide() },
                toggleLaunchAtLogin: {
                    AppLifecycle.setLaunchAtLogin(AppLifecycle.loginItemState == .disabled)
                },
                showWindow: { [weak self] in self?.showWindow() },
                switchRole: { [weak self] in self?.switchRoleTapped() },
                checkForUpdates: { MainActor.assumeIsolated { UpdateController.shared.checkForUpdates(nil) } },
                quit: { [weak self] in self?.confirmQuit() }))
    }

    @objc private func showPermissionGuide() {
        permissionGuide.show()
        watchPermissions()
    }

    /// 权限未齐时每 2s 复查一次,更新菜单栏图标与状态行;齐了即停。
    private func watchPermissions() {
        permissionWatch?.invalidate()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.refreshStatus()
            if HostPermission.requiredGranted { timer.invalidate(); self.permissionWatch = nil }
        }
        RunLoop.main.add(t, forMode: .common)
        permissionWatch = t
    }

    private func confirmQuit() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "Quit RemoteMac?")
        alert.informativeText = String(localized: "This Mac can’t be controlled remotely until RemoteMac is opened again.")
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn { NSApp.terminate(nil) }
    }

    /// 停止(由顶层 AppDelegate 在退出/切换角色时调用)。
    func stop() {
        statusBar?.remove(); statusBar = nil
        latencyLogTimer?.invalidate(); latencyLogTimer = nil
        permissionGuide.close()
        permissionWatch?.invalidate(); permissionWatch = nil
        captureStopWork?.cancel(); captureStopWork = nil
        captureWanted = false    // 挂起的重启/迟到的启动结果看到它即放弃
        stopCaptureIfRunning()
        encoder.stop()
        server.stop(waitUntilDone: true)   // 等会话结束回调跑完(释放被控端上按住的键)再返回
        clipboardSync.stop()
        sleepInhibitor.end()
    }
    /// 被控端须常驻:顶层 AppDelegate 据此让"关窗不退出"。
    var staysResidentOnWindowClose: Bool { true }
    /// 唤出被控端小窗口(菜单栏「显示被控端窗口」/ 再次打开 app)。
    func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 点「切换角色」:收起本窗口,请求顶层回到角色选择(AppDelegate 负责 stop 本端)。
    @objc private func switchRoleTapped() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "Stop using this Mac as a Host?")
        alert.informativeText = String(localized: "The Host service stops, the menu bar icon goes away and launch at login is turned off. You can choose a role again afterwards.")
        alert.addButton(withTitle: String(localized: "Switch role"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        window.orderOut(nil)
        onSwitchRole?()
    }

    /// 点远控码 → 复制到剪贴板,并短暂反馈。
    @objc private func copyCode() {
        guard relayConfig != nil, !currentRoom.isEmpty else { return }   // 局域网无码
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(currentRoom, forType: .string)
        copyHint.stringValue = String(localized: "✓ Copied to the clipboard")
        copyHint.textColor = .systemGreen
        copyHintReset?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.copyHint.stringValue = String(localized: "Click the room code to copy it")
            self?.copyHint.textColor = .tertiaryLabelColor
        }
        copyHintReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    // MARK: - 配对口令

    /// 配置优先;否则读钥匙串,**确认没有**才生成一个存下(首次运行)。
    /// 钥匙串读失败 → 返回 false,不生成新口令(否则会悄悄换掉口令、已配对的控制端全部失效)。
    @discardableResult
    private func loadPairingSecret() -> Bool {
        if let configured = PairingSecret.configured() {
            pairingSecret = configured
            secretFromConfig = true
            return true
        }
        secretFromConfig = false
        do {
            if let stored = try PairingStore.load(.host) {
                pairingSecret = stored
            } else {
                let fresh = PairingSecret.generate()
                guard PairingStore.save(fresh, .host) else { pairingSecret = ""; return false }
                pairingSecret = fresh
                NSLog("[RemoteMac] 已生成新的配对口令(存入钥匙串)")
            }
            return true
        } catch {
            pairingSecret = ""
            return false
        }
    }

    private var hasPairingSecret: Bool { !PairingSecret.canonical(pairingSecret).isEmpty }

    private func updateSecretDisplay() {
        if secretFromConfig {
            secretLabel.stringValue = String(localized: "Read from configuration")
            secretLabel.font = .systemFont(ofSize: 13)
            secretLabel.textColor = .secondaryLabelColor
            secretCaption.stringValue = String(localized: "Pairing secret (REMOTEMAC_SECRET / relay.conf)")
            regenerateButton.isHidden = true
        } else if !hasPairingSecret {
            secretLabel.stringValue = String(localized: "Keychain unavailable")
            secretLabel.textColor = .systemRed
            secretCaption.stringValue = String(localized: "Keychain locked: unlock it, then toggle “Allow remote control”")
        } else {
            secretLabel.stringValue = pairingSecret
            secretLabel.textColor = .labelColor
            secretCaption.stringValue = String(localized: "Pairing secret (enter it on the Controller the first time)")
        }
    }

    @objc private func copySecret() {
        guard !secretFromConfig, hasPairingSecret else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(pairingSecret, forType: .string)
        let normal = secretCaption.stringValue
        secretCaption.stringValue = String(localized: "✓ Pairing secret copied")
        secretCaption.textColor = .systemGreen
        secretCaptionReset?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.secretCaption.stringValue = normal
            self?.secretCaption.textColor = .secondaryLabelColor
        }
        secretCaptionReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    /// 重新生成配对口令:所有已配对的控制端须重新填入新口令(当前会话立即断开)。
    @objc private func regenerateSecret() {
        guard !secretFromConfig else { return }
        NSApp.activate(ignoringOtherApps: true)   // 从菜单栏触发时 app 可能不在前台,弹窗会被压在后面
        let alert = NSAlert()
        alert.messageText = String(localized: "Regenerate the pairing secret?")
        alert.informativeText = String(localized: "The old secret stops working immediately: the current connection drops and every Controller must enter the new secret to connect again.")
        alert.addButton(withTitle: String(localized: "Regenerate"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let fresh = PairingSecret.generate()
        guard PairingStore.save(fresh, .host) else {
            showStatusNotice(String(localized: "⚠️ Couldn’t write to the Keychain; the pairing secret was not changed"))
            return
        }
        pairingSecret = fresh
        updateSecretDisplay()
        // 外网:同时换远控码。中转会记住"远控码 ↔ 旧口令令牌",沿用旧码会被当成冒名者拒绝。
        if relayConfig != nil { rotateRoomCode() }
        applyServing()   // 用新口令重启服务(旧会话断开)
    }

    // MARK: - 被控开关 / 状态

    @objc private func toggleServing(_ sender: NSButton) {
        serving = (sender.state == .on)
        applyServing()
    }

    /// 刷新远控码:生成新码并持久化、旧码立即失效(已连的控制端会断,需用新码重连)。
    @objc private func refreshCode() {
        guard relayConfig != nil else { return }   // 局域网无码
        rotateRoomCode()
        clientConnected = false
        applyServing()   // 用新码重连中转
    }

    private func rotateRoomCode() {
        currentRoom = RoomCode.generate()
        UserDefaults.standard.set(currentRoom, forKey: Self.savedRoomKey)   // 存下,重启沿用这个新码
        relayConfig = relayConfig?.with(room: currentRoom)
        codeLabel.stringValue = currentRoom
    }

    /// 按 `serving` 启停服务:开 → 连中转/起局域网监听;关 → 停服务(中转上无 Host 在场,连不上)。
    /// 启动前先 stop() 彻底清理旧连接/channel,避免快速切换开关时新旧状态并存(竞态)。
    private func applyServing() {
        server.stop()
        clientConnected = false
        // 口令缺失(钥匙串读失败)时每次启服前重试一次;仍不行就不服务——绝不以空口令/明文运行。
        if serving && !hasPairingSecret {
            loadPairingSecret()
            updateSecretDisplay()
        }
        if serving && !hasPairingSecret {
            refreshStatus()
            statusLabel.stringValue = String(localized: "⊘ No pairing secret, service not started")
            statusLabel.textColor = .systemRed
            return
        }
        if serving {
            if let relay = relayConfig {
                server.startRelay(relay, keys: pairingKeys)
            } else {
                server.start(keys: pairingKeys)
            }
        }
        refreshStatus()
    }

    /// 收到 Client 反馈(收帧 fps)→ 比本机发帧 fps,投递率喂控制器 → 改码率。仅 adaptive 开启时。
    private func handleFeedback(clientFps: Double) {
        guard adaptive != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastFeedbackUptime
        lastFeedbackUptime = now
        frameCountLock.lock(); let sent = sentFrameCount; sentFrameCount = 0; frameCountLock.unlock()
        guard elapsed > 0.2 else { return }
        let hostFps = Double(sent) / elapsed
        guard hostFps > 1 else { return }   // 本机几乎没发(静止画面)→ 不调,避免误判拥塞
        let ratio = min(1.0, clientFps / hostFps)
        // 显式取出→mutate→写回:避免对可选 struct 用 ?. 调 mutating 方法时状态写不回的歧义。
        guard var controller = adaptive else { return }
        let newBitrate = controller.update(deliveryRatio: ratio)
        adaptive = controller
        encoder.updateBitRate(newBitrate)
    }

    /// 状态行临时提示(数秒后恢复为当前连接状态)。
    private var statusNoticeReset: DispatchWorkItem?
    private func showStatusNotice(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.textColor = .systemOrange
        menuNotice = text
        statusNoticeReset?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.menuNotice = nil; self?.refreshStatus() }
        statusNoticeReset = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    private func refreshStatus() {
        // 同步「对端在场」镜像给捕获/编码线程(所有 serving/clientConnected 变化都经过这里)。
        setPeerActive(serving && clientConnected)
        updateCaptureDemand(active: serving && clientConnected)
        statusBar?.refreshIcon()
        if serving && !HostPermission.requiredGranted {
            statusLabel.stringValue = String(localized: "⚠️ Permissions incomplete — click “Permissions…” at the top right")
            statusLabel.textColor = .systemOrange
        } else if !serving {
            statusLabel.stringValue = String(localized: "⊘ Off")
            statusLabel.textColor = .secondaryLabelColor
        } else if clientConnected {
            statusLabel.stringValue = String(localized: "● Controller connected")
            statusLabel.textColor = .systemGreen
        } else {
            statusLabel.stringValue = String(localized: "○ Waiting for a connection")
            statusLabel.textColor = .secondaryLabelColor
        }
    }
}
