import AppKit
import CoreMedia
import CoreVideo

/// Host (controlled Mac) controller. **Small window**: only the room code, the "Allow remote control" toggle and one status line.
/// No local preview mirror anymore (watching your own screen is pointless, and it saves the CPU of "decoding yourself").
/// Runs continuously in the background: capture screen → HEVC encode → (end-to-end encrypted on WAN) push to the controller.
///
/// In the single-app architecture the top-level `AppDelegate` (role picker) calls `start()` once "Host" is chosen; not an NSApplicationDelegate.
final class HostController: NSObject {
    private var window: NSWindow!
    private let capture = ScreenCaptureEngine()
    private let encoder = HEVCEncoder()
    private let server = HostServer()
    private let injector = EventInjector()
    /// Audio packing: AAC by default (saves WAN bandwidth); `REMOTEMAC_AUDIO_PCM=1` falls back to uncompressed Float32.
    private let audioPacker = AudioPacker(useAAC: ProcessInfo.processInfo.environment["REMOTEMAC_AUDIO_PCM"] != "1")
    /// Prevents idle sleep while the Host runs, if "Keep this Mac awake" is on (see SleepInhibitor).
    private let sleepInhibitor = SleepInhibitor()
    /// Bidirectional clipboard sync (plain text).
    private let clipboardSync = ClipboardSync()
    /// Adaptive bitrate (opt-in in Settings / REMOTEMAC_ADAPTIVE=1). nil = fixed bitrate.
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
    /// Injected by the top-level AppDelegate: "Switch role" stops this side and returns to the role picker.
    var onSwitchRole: (() -> Void)?
    /// Menu bar icon + menu (the host's always-present entry point).
    private var statusBar: HostStatusBar?
    private let permissionGuide = PermissionGuideController()
    /// Temporary warning at the top of the menu (e.g. room code taken); expires together with the status-line notice.
    private var menuNotice: String?
    /// Periodic recheck while permissions are incomplete (the user may flip them on in System Settings); stops once all are granted.
    private var permissionWatch: Timer?

    /// Current room code (generated and **persisted**: not changed on every launch, reused after restart; only changes on "Refresh").
    private var currentRoom = ""
    /// UserDefaults key for the persisted room code (domain = bundle id icu.lucas.RemoteMac).
    private static let savedRoomKey = "remotemac.hostRoom"
    /// WAN relay config (if any). Decides whether we serve via relay or LAN, and which room code is shown.
    private var relayConfig: RelayConfig?
    /// Pairing passphrase (required by protocol v2, for both LAN and WAN). Config wins; otherwise the one auto-generated in the Keychain on first run.
    private var pairingSecret = ""
    /// Passphrase comes from config (Settings / REMOTEMAC_SECRET / relay.conf) → not shown in the window and cannot be regenerated.
    private var secretFromConfig = false
    private var pairingKeys: PairingKeys { PairingKeys(secret: pairingSecret) }
    /// Whether remote control is allowed (the toggle). Off → service stops; no Host present on the relay, so nobody can connect.
    private var serving = true
    private var clientConnected = false
    /// "Peer present" mirror (= serving && clientConnected), read by capture/encode callback threads.
    /// With nobody watching, HEVC/AAC encoding is skipped (the sender would drop it anyway), so an idle resident host doesn't burn CPU/power.
    /// Written on the main thread (refreshStatus), read on the capture thread; lock-protected.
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
        // New viewer: encode the next frame as a keyframe so with an active screen there's no wait for the keyframe interval (~1s) / idle resend (0.5s).
        if v && !was { setForceKeyframeNext() }
    }

    /// "Force keyframe on next frame" flag. Set by the client's ZKKR request, a new viewer, or capture recovery;
    /// consumed when the capture callback encodes (set/consume happen on network and capture threads; lock-protected). Idempotent: repeated sets cost only one extra keyframe.
    private let keyframeFlagLock = NSLock()
    private var _forceKeyframeNext = false
    private func setForceKeyframeNext() {
        keyframeFlagLock.lock(); _forceKeyframeNext = true; keyframeFlagLock.unlock()
    }
    private func consumeForceKeyframe() -> Bool {
        keyframeFlagLock.lock(); defer { keyframeFlagLock.unlock() }
        let v = _forceKeyframeNext; _forceKeyframeNext = false; return v
    }

    // MARK: - On-demand screen capture + capture self-healing
    //
    // **Capture only while an authenticated controller is present**: with nobody watching ScreenCaptureKit stays off, so the menu bar "recording" indicator isn't always lit.
    // Controller connects → start capture immediately (first frame forced keyframe); disconnects → stop after a `captureIdleGrace`-second grace
    // (so reconnects / re-handshakes within the grace period don't toggle capture on and off).
    //
    // The state machine guarantees **at most one start in flight**: SCStream start is async, and starting again while one is in flight lets
    // the two completion callbacks overwrite each other's stream reference in the engine, leaking an unstoppable capture stream (indicator stuck on).
    // Dying while running (display deep sleep, logout, SCK failure) goes through onError → auto-restart with backoff if still wanted.

    private enum CaptureState { case idle, starting, running }
    private var captureState = CaptureState.idle
    /// Whether capture is wanted (= a controller is present, or we're in the grace period after it left). Main thread only.
    private var captureWanted = false
    private var captureStopWork: DispatchWorkItem?
    private static let captureIdleGrace: TimeInterval = 5
    /// Exponential backoff for capture restarts (seconds). Reset on success; capped at 30s.
    private var captureBackoff: TimeInterval = 1

    /// Called by refreshStatus when "controller present / absent" changes (main thread).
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
                NSLog("[RemoteMac] No controller, screen capture stopped")
            }
            captureStopWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.captureIdleGrace, execute: work)
        }
    }

    private func startCaptureIfNeeded() {
        guard captureWanted, captureState == .idle else { return }
        // Without Screen Recording permission, don't touch ScreenCaptureKit (each retry could trigger a system prompt);
        // permission is granted via the permission guide and usually needs a process restart to take effect, so a slow recheck is enough here.
        guard HostPermission.screenRecording.status == .granted else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.startCaptureIfNeeded() }
            return
        }
        captureState = .starting
        capture.start { [weak self] error in
            guard let self else { return }
            if let error {
                self.captureState = .idle
                NSLog("[RemoteMac] Failed to start capture, retrying later: \(error)")
                self.scheduleCaptureRestart()
                return
            }
            self.captureState = .running
            // The controller left (and the grace period passed) while the start was in flight → tear down now, no ghost capture.
            guard self.captureWanted else { self.stopCaptureIfRunning(); return }
            self.captureBackoff = 1
            self.setForceKeyframeNext()   // first frame is a keyframe so the controller shows a picture immediately
            NSLog("[RemoteMac] Screen capture started")
        }
    }

    /// Stops a running capture. Does nothing while a start is in flight: its completion sees captureWanted=false and tears down itself.
    private func stopCaptureIfRunning() {
        guard captureState == .running else { return }
        capture.stop()
        captureState = .idle
    }

    /// Schedules one restart using the current backoff (main thread); it only starts if still wanted by then.
    private func scheduleCaptureRestart() {
        guard captureWanted else { return }
        let delay = captureBackoff
        captureBackoff = min(captureBackoff * 2, 30)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.startCaptureIfNeeded() }
    }

    /// Starts the host (called by the top-level AppDelegate).
    /// `showWindow`: the user just chose Host → show the window; launch at login / remembered role → silent, menu bar only.
    /// Either way, the permission guide pops up if required permissions are missing.
    func start(showWindow: Bool) {
        loadPairingSecret()
        let w: CGFloat = 360, h: CGFloat = 300
        let leftX: CGFloat = 22                 // shared left margin; all content left-aligns with "Switch role"
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h),
                          styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = String(localized: "RemoteMac — Host")
        // 🔴 Must be false: the host stays resident after its window closes (reopenable from the Dock). The default true releases the window
        // on close, and a later showWindow() touches the freed window → objc_retain dangling-pointer crash.
        window.isReleasedWhenClosed = false
        guard let content = window.contentView else { return }

        // ‹ Switch role (top left, left edge exactly aligned with the content below)
        let back = makeLinkLabel(String(localized: "‹ Switch role"), target: self, action: #selector(switchRoleTapped))
        back.frame = NSRect(x: leftX, y: h - 32, width: 110, height: 18)
        content.addSubview(back)

        // Permissions… (top right)
        let perms = makeLinkLabel(String(localized: "Permissions…"), target: self, action: #selector(showPermissionGuide))
        perms.alignment = .right
        perms.frame = NSRect(x: w - leftX - 110, y: h - 32, width: 110, height: 18)
        content.addSubview(perms)

        // "Room code" / "LAN mode" caption (left)
        captionLabel = NSTextField(labelWithString: String(localized: "Room code"))
        captionLabel.font = .systemFont(ofSize: 12, weight: .medium)
        captionLabel.textColor = .secondaryLabelColor
        captionLabel.alignment = .left
        captionLabel.frame = NSRect(x: leftX, y: h - 64, width: w - leftX * 2, height: 15)
        content.addSubview(captionLabel)

        // Room code in large type (left, click to copy)
        codeLabel = NSTextField(labelWithString: "—")
        codeLabel.font = .monospacedSystemFont(ofSize: 32, weight: .bold)
        codeLabel.alignment = .left
        codeLabel.frame = NSRect(x: leftX, y: h - 106, width: 214, height: 38)
        codeLabel.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(copyCode)))
        content.addSubview(codeLabel)

        // Refresh room code (right of the code, using horizontal space instead of stacking in one column)
        refreshButton = NSButton(title: String(localized: "↻ Refresh"), target: self, action: #selector(refreshCode))
        refreshButton.bezelStyle = .rounded
        refreshButton.controlSize = .small
        refreshButton.sizeToFit()
        let rbw = max(refreshButton.frame.width, 72)
        refreshButton.frame = NSRect(x: w - leftX - rbw, y: h - 100, width: rbw, height: 26)
        content.addSubview(refreshButton)

        // Copy hint / feedback (left, below the room code)
        copyHint = NSTextField(labelWithString: String(localized: "Click the room code to copy it"))
        copyHint.font = .systemFont(ofSize: 11)
        copyHint.textColor = .tertiaryLabelColor
        copyHint.alignment = .left
        copyHint.frame = NSRect(x: leftX, y: h - 128, width: 220, height: 14)
        content.addSubview(copyHint)

        // Pairing passphrase (pasted once on the controller's first connection; click to copy) + Regenerate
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

        // "Allow remote control" toggle (left)
        enableButton = NSButton(checkboxWithTitle: String(localized: "Allow remote control"), target: self, action: #selector(toggleServing(_:)))
        enableButton.state = .on
        enableButton.sizeToFit()
        enableButton.frame = NSRect(x: leftX, y: 56, width: enableButton.frame.width, height: 20)
        content.addSubview(enableButton)

        // Connection status (left, with a dot)
        // Two lines: the English notices (relay refused / wrong passphrase etc.) don't fit on one.
        statusLabel = NSTextField(wrappingLabelWithString: String(localized: "○ Waiting for a connection"))
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .left
        statusLabel.isSelectable = false
        statusLabel.maximumNumberOfLines = 2
        statusLabel.frame = NSRect(x: leftX, y: 12, width: w - leftX * 2, height: 32)
        content.addSubview(statusLabel)

        window.center()
        // Accessibility/Screen Recording requests are all handled by the permission guide (no system dialogs at launch anymore).
        // Always-on remote control: prevent system/display idle sleep (otherwise the Mac sleeps while you're away, can't be reached, and capture stalls).
        // The setting can be switched in Settings while the Host runs.
        applyKeepAwake()
        keepAwakeObserver = NotificationCenter.default.addObserver(
            forName: AppSettings.keepAwakeDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.applyKeepAwake()
        }

        // "Controller connected" = a session authenticated with the pairing passphrase (same meaning on LAN/WAN; a bare TCP/relay connection doesn't count).
        server.onSessionStarted = { [weak self] in
            DispatchQueue.main.async { self?.clientConnected = true; self?.refreshStatus() }
        }
        // Session ended: first release held keys/mouse buttons on the server queue (same thread as injection), then update status.
        // Strongly hold injector: this controller may already be freed on role switch/quit, and releasing keys must not be skipped.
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
        // Reverse channel: input events from the authenticated session → inject (on the server queue; CGEventPost is thread-safe).
        server.onInputEvent = { [weak self] event in self?.injector.inject(event) }

        // Bidirectional clipboard sync: local (Studio) copy → push to controller; controller's text → write locally (NSPasteboard needs the main thread).
        server.onClipboard = { [weak self] text in
            DispatchQueue.main.async { self?.clipboardSync.applyRemote(text) }
        }
        clipboardSync.onLocalChange = { [weak self] text in self?.server.sendClipboard(text) }
        clipboardSync.start()

        // Adaptive bitrate: the client reports received fps every second → compare with local sent fps → adjust bitrate (on the main thread).
        server.onFeedback = { [weak self] clientFps in
            DispatchQueue.main.async { self?.handleFeedback(clientFps: clientFps) }
        }

        // When the client can't decode it requests a keyframe (ZKKR) → force IDR on the next frame (the flag is thread-safe, no main-thread hop needed).
        server.onKeyframeRequest = { [weak self] in self?.setForceKeyframeNext() }

        // WAN mode (a relay set in Settings / REMOTEMAC_RELAY / relay.conf) → outbound to the relay; otherwise LAN Bonjour.
        if let relay = RelayConfig.load() {
            relayConfig = relay
            NSLog("[RemoteMac] Host WAN mode → relay %@:%d (end-to-end encrypted)", relay.host, Int(relay.port))
            // WAN quality (Settings, or env; restart RemoteMac after changing). Default: **native resolution + 7 Mbps** (clarity vs. responsiveness).
            //   Maximum resolution (REMOTEMAC_WAN_MAXDIM)  cap on the long side; 0 = native. On weak networks use 1920/1440 to save bandwidth
            //   Bitrate (REMOTEMAC_WAN_BITRATE)            bps (default 7_000_000); still laggy → lower it (5000000/4000000); want sharper and the link can take it → raise it
            //   REMOTEMAC_WAN_KEYFRAME                     keyframe interval in frames (default 60; env only)
            // ⚠️ Trade-off: bitrate is the main driver of latency. Higher is sharper but eats bandwidth; saturating the link causes bufferbloat that slows everything (input too).
            //    Resolution barely affects latency, only "sharpness at a given bitrate". The encoder has a DataRateLimits (1.5x) hard cap, plus the relay drops frames on slow links as a fallback.
            let env = AppSettings.environment
            let wanBitrate = AppSettings.wanBitrate
            let wanMaxDim = AppSettings.wanMaxDimension
            let wanKey = env["REMOTEMAC_WAN_KEYFRAME"].flatMap { Int($0) } ?? 60
            encoder.bitRate = wanBitrate
            encoder.maxKeyFrameInterval = wanKey
            capture.maxDimension = wanMaxDim > 0 ? wanMaxDim : nil   // 0 = native resolution (no downscaling)
            NSLog("[RemoteMac] WAN quality: %@ + %dMbps", wanMaxDim > 0 ? "long side \(wanMaxDim)" : "native resolution", wanBitrate / 1_000_000)
            // Adaptive bitrate (opt-in). By default ceiling = start bitrate (protective: only lowers under congestion, never probes upward = no oscillation);
            // set REMOTEMAC_WAN_BITRATE_MAX to allow climbing to that cap when the network is good.
            if AppSettings.adaptiveBitrate {
                let floor = env["REMOTEMAC_WAN_BITRATE_MIN"].flatMap { Int($0) } ?? 2_000_000
                let ceiling = env["REMOTEMAC_WAN_BITRATE_MAX"].flatMap { Int($0) } ?? wanBitrate
                adaptive = AdaptiveBitrateController(start: wanBitrate, floor: floor, ceiling: ceiling)
                NSLog("[RemoteMac] Adaptive bitrate on: start %dM, min %dM, max %dM", wanBitrate/1_000_000, floor/1_000_000, ceiling/1_000_000)
            }
            // Room code: if REMOTEMAC_ROOM is set use that fixed code (testing/always-on); otherwise it's **persisted**:
            // reuse the last saved code (stable across restarts), generating and saving a random one only on first run. Changes only on "Refresh".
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
            codeLabel.stringValue = HostIdentity.displayName   // this is the name shown in the controller's list
            refreshButton.isHidden = true   // no room code on LAN, hide Refresh
            copyHint.isHidden = true        // nothing to copy
        }
        applyServing()   // start the service per the toggle (on by default)

        // Encode side: NV12 pixel buffer → HEVC → VideoFramePacket → push. Callbacks run on the capture queue.
        // With nobody watching (isPeerActive=false) encoding is skipped; the sender would drop it anyway, so encoding is pure wasted CPU.
        // Once a controller connects, regular frames / idle resend (≤0.5s, forced keyframe) bring the picture back immediately.
        // Link backlogged (frame acks slow to return) → skip encoding this frame: don't keep piling into the send buffer, so latency doesn't accumulate.
        capture.onSampleBuffer = { [weak self] sampleBuffer in
            guard let self, self.isPeerActive, !self.server.shouldSkipVideoFrame(),
                  let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            self.encoder.encode(pb, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                forceKeyframe: self.consumeForceKeyframe())
        }
        // When the screen is idle, resend the last frame at low frequency (forced keyframe) so a static screen / new connection shows up at once without the user moving anything.
        // Runs serially on the capture queue with onSampleBuffer, so encoder PTS stays monotonic (host clock).
        capture.onIdleResend = { [weak self] pb, pts in
            guard let self, self.isPeerActive, !self.server.shouldSkipVideoFrame() else { return }
            self.encoder.encode(pb, pts: pts, forceKeyframe: true)
        }
        // Once the backlog clears, immediately deliver the latest frame (a normal P-frame is fine; the reference chain is intact).
        capture.onRedeliver = { [weak self] pb, pts in
            guard let self, self.isPeerActive else { return }
            self.encoder.encode(pb, pts: pts, forceKeyframe: self.consumeForceKeyframe())
        }
        server.onVideoBacklogCleared = { [weak self] in self?.capture.redeliverLastFrame() }
        startLatencyLog()
        // Capture died mid-run (display deep sleep / logout / SCK failure) → tear down cleanly and auto-recover with backoff; the host must never stay black for good.
        capture.onError = { [weak self] error in
            NSLog("[RemoteMac] Capture interrupted, will recover automatically: \(error)")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.captureState == .running else { return }
                self.capture.stop()
                self.captureState = .idle
                self.scheduleCaptureRestart()   // only restarts if a controller is still present
            }
        }

        // Audio side: system audio frames → (AAC/PCM) AudioPacket → pushed to the client over the same connection (callback on the capture audio queue, thread-safe).
        // One frame may yield 0..N packets after AAC encoding (1024 samples each), sent one by one. Also skipped when nobody is watching.
        capture.onAudioSampleBuffer = { [weak self] sampleBuffer in
            guard let self, self.isPeerActive else { return }
            for packet in self.audioPacker.pack(sampleBuffer) { self.server.send(packet) }
        }

        // Send side: push every frame to the client (HostServer drops it internally when not connected). No local decode preview anymore.
        // With adaptive bitrate on, also count sent frames (for handleFeedback to compute local send fps).
        encoder.onPacket = { [weak self] packet in
            guard let self else { return }
            self.server.send(packet)
            if self.adaptive != nil {
                self.frameCountLock.lock(); self.sentFrameCount += 1; self.frameCountLock.unlock()
            }
        }

        // Don't start capture here: wait for a controller to connect (refreshStatus → updateCaptureDemand).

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
            // Back from a restart for permissions, and all are granted → show the window as "done" feedback
            AppLifecycle.permissionGuidePending = false
            self.showWindow()
        }
        refreshStatus()
    }

    // MARK: - Latency stats

    private var latencyLogTimer: Timer?
    private var lastSkipped = 0

    /// While a controller is present, log one line every 5s with the measured video round trip (frame sent → controller ack) and skipped frames, to debug responsiveness.
    private func startLatencyLog() {
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.isPeerActive else { return }
            let s = self.server.videoPacer.stats()
            let ms = { (v: Double?) in v.map { String(format: "%.0f", $0 * 1000) } ?? "—" }
            NSLog("[RemoteMac][latency] video round trip min %@ms / last %@ms, %d frames in flight, %d frames skipped encoding in 5s",
                  ms(s.minRTT), ms(s.lastRTT), s.inFlight, s.skipped - self.lastSkipped)
            self.lastSkipped = s.skipped
        }
        RunLoop.main.add(t, forMode: .common)
        latencyLogTimer = t
    }

    // MARK: - Menu bar / permissions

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
                showSettings: { SettingsWindowController.shared.show() },
                switchRole: { [weak self] in self?.switchRoleTapped() },
                checkForUpdates: { MainActor.assumeIsolated { UpdateController.shared.checkForUpdates(nil) } },
                quit: { [weak self] in self?.confirmQuit() }))
    }

    @objc private func showPermissionGuide() {
        permissionGuide.show()
        watchPermissions()
    }

    /// While permissions are incomplete, recheck every 2s and update the menu bar icon and status line; stop once all are granted.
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

    /// Stop (called by the top-level AppDelegate on quit / role switch).
    func stop() {
        statusBar?.remove(); statusBar = nil
        latencyLogTimer?.invalidate(); latencyLogTimer = nil
        permissionGuide.close()
        permissionWatch?.invalidate(); permissionWatch = nil
        captureStopWork?.cancel(); captureStopWork = nil
        captureWanted = false    // a pending restart / late start result sees this and gives up
        stopCaptureIfRunning()
        encoder.stop()
        server.stop(waitUntilDone: true)   // wait for the session-ended callback (releasing keys held on the host) before returning
        clipboardSync.stop()
        if let keepAwakeObserver { NotificationCenter.default.removeObserver(keepAwakeObserver) }
        keepAwakeObserver = nil
        sleepInhibitor.end()
    }

    private var keepAwakeObserver: NSObjectProtocol?

    /// Holds or releases the sleep assertion to match the "Keep this Mac awake" setting.
    private func applyKeepAwake() {
        if AppSettings.keepAwake {
            sleepInhibitor.begin(reason: "RemoteMac: Host service running")
        } else {
            sleepInhibitor.end()
        }
    }
    /// The host must stay resident: the top-level AppDelegate uses this to keep running when the window closes.
    var staysResidentOnWindowClose: Bool { true }
    /// Brings up the small host window (menu bar "Show Host window" / reopening the app).
    func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// "Switch role": hide this window and ask the top level to go back to the role picker (AppDelegate stops this side).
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

    /// Click the room code → copy it to the clipboard with brief feedback.
    @objc private func copyCode() {
        guard relayConfig != nil, !currentRoom.isEmpty else { return }   // no code on LAN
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

    // MARK: - Pairing passphrase

    /// Config wins; otherwise read the Keychain and generate and store one only if it's **confirmed absent** (first run).
    /// Keychain read failure → return false and don't generate a new one (otherwise the passphrase would silently change and every paired controller would break).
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
                NSLog("[RemoteMac] Generated a new pairing passphrase (saved to the Keychain)")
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
            secretCaption.stringValue = String(localized: "Fixed pairing secret (from Settings or configuration)")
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

    /// Regenerate the pairing passphrase: every paired controller must enter the new one (the current session drops immediately).
    @objc private func regenerateSecret() {
        guard !secretFromConfig else { return }
        NSApp.activate(ignoringOtherApps: true)   // when triggered from the menu bar the app may not be frontmost, and the alert would be buried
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
        // WAN: rotate the room code too. The relay remembers "room code ↔ old passphrase token", so keeping the old code would get us rejected as an impostor.
        if relayConfig != nil { rotateRoomCode() }
        applyServing()   // restart the service with the new passphrase (old session drops)
    }

    // MARK: - Serving toggle / status

    @objc private func toggleServing(_ sender: NSButton) {
        serving = (sender.state == .on)
        applyServing()
    }

    /// Refresh the room code: generate and persist a new one; the old code stops working at once (connected controllers drop and must reconnect with the new code).
    @objc private func refreshCode() {
        guard relayConfig != nil else { return }   // no code on LAN
        rotateRoomCode()
        clientConnected = false
        applyServing()   // reconnect to the relay with the new code
    }

    private func rotateRoomCode() {
        currentRoom = RoomCode.generate()
        UserDefaults.standard.set(currentRoom, forKey: Self.savedRoomKey)   // save it so restarts reuse the new code
        relayConfig = relayConfig?.with(room: currentRoom)
        codeLabel.stringValue = currentRoom
    }

    /// Start/stop the service per `serving`: on → connect to relay / start LAN listener; off → stop (no Host on the relay, nobody can connect).
    /// stop() first to fully clean up old connections/channels, so rapid toggling never leaves old and new state coexisting (race).
    private func applyServing() {
        server.stop()
        clientConnected = false
        // Passphrase missing (Keychain read failed): retry once before each start; if still missing, don't serve. Never run with an empty passphrase / in plaintext.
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

    /// Client feedback (received fps) → compare with local sent fps, feed the delivery ratio to the controller → change bitrate. Only when adaptive is on.
    private func handleFeedback(clientFps: Double) {
        guard adaptive != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastFeedbackUptime
        lastFeedbackUptime = now
        frameCountLock.lock(); let sent = sentFrameCount; sentFrameCount = 0; frameCountLock.unlock()
        guard elapsed > 0.2 else { return }
        let hostFps = Double(sent) / elapsed
        guard hostFps > 1 else { return }   // barely sent anything (static screen) → don't adjust, to avoid misreading it as congestion
        let ratio = min(1.0, clientFps / hostFps)
        // Explicit read → mutate → write back: avoids ambiguity where calling a mutating method via ?. on an optional struct might not write the state back.
        guard var controller = adaptive else { return }
        let newBitrate = controller.update(deliveryRatio: ratio)
        adaptive = controller
        encoder.updateBitRate(newBitrate)
    }

    /// Temporary status-line notice (reverts to the current connection status after a few seconds).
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
        // Sync the "peer present" mirror to the capture/encode threads (every serving/clientConnected change goes through here).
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
