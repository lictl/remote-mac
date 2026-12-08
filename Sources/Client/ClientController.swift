import AppKit
import CoreMedia

/// Client (controller) delegate. **Two-stage UI**:
/// 1) On start, show a **small connect window**: enter the remote code, click "Connect";
/// 2) Once connected, open the **large session window** (remote picture, clean, no overlays).
/// Closing the session window = disconnect and return to the connect window.
/// In the single-app architecture, the top-level `AppDelegate` (role picker) calls `start()` after
/// "Client" is chosen; this is not an NSApplicationDelegate.
final class ClientController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    // Connect window (small)
    private var connectWindow: NSWindow!
    private var captionLabel: NSTextField!
    private var codeField: NSTextField!
    /// LAN: list of discovered hosts (takes the place of the remote-code field).
    private var hostPopup: NSPopUpButton!
    private let hostBrowser = HostBrowser()
    private var discoveredHosts: [DiscoveredHost] = []
    /// ID of the selected host (keeps the selection across list refreshes); the last connected one is remembered and preselected next time.
    private var selectedHostID: String?
    private static let lastHostKey = "remotemac.lastHostID"
    /// Host ID for this connection attempt (the passphrase is stored under it after auth succeeds). nil = WAN.
    private var attemptHostID: String?
    /// Pairing passphrase input (shown in the host window; saved to the Keychain after a successful connection and prefilled next time).
    private var secretField: NSTextField!
    private var secretCaption: NSTextField!
    private var connectButton: NSButton!
    private var connectStatus: NSTextField!
    private var backButton: NSTextField!
    /// Injected by the top-level AppDelegate: on "Switch role", stop this side and return to the role picker.
    var onSwitchRole: (() -> Void)?
    // Session window (large)
    private var sessionWindow: NSWindow!
    private var controlView: RemoteControlView!
    /// Centered status overlay in the session window: connecting / waiting for picture / no picture (host not running, etc.). Hidden on the first frame.
    private var sessionStatus: NSTextField!
    private var firstFrameReceived = false
    /// Whether the host is online, as reported by the relay (WAN mode).
    private var peerOnline = false
    /// After reaching the relay, if there's still no picture after N seconds → the host may be offline or lack permissions; show troubleshooting hints.
    private var noVideoTimer: Timer?
    private static let noVideoTimeout: TimeInterval = 3.5

    /// Base WAN relay config (address + passphrase); each connection derives from it via `with(room:)`. nil = LAN (no code needed).
    private var relayConfigBase: RelayConfig?
    /// Passphrase comes from config (Settings / REMOTEMAC_SECRET / relay.conf) → the input field is disabled.
    private var secretFromConfig = false
    /// Passphrase used for this attempt; written to the Keychain only after auth succeeds (wrong ones are not stored).
    private var attemptSecret: String?
    /// Keys/mouse buttons sent to the host and not yet released. When the session window loses focus or closes, send the releases (after that the real keyUp lands locally and the host never sees it).
    private var heldInput = HeldInputTracker()
    /// Whether the transport became ready during this attempt (TCP reached the host/relay).
    /// Splits timeouts into two cases: couldn't connect at all vs connected but no picture (wrong passphrase/permissions).
    private var sawTransportReady = false
    private let conn = ClientConnection()
    private let builder = HEVCSampleBufferBuilder()
    private let audioPlayer = AudioPlayer()
    /// System keyboard capture / trackpad gesture capture (CGEventTap; held strongly: refcon is passUnretained(self), so they must outlive the tap).
    private let keyCapture = SystemKeyCapture()
    private let gestureCapture = GestureCapture()
    private var accessibilityTrusted = true
    /// Two-way clipboard sync (plain text).
    private let clipboardSync = ClipboardSync()
    /// Link feedback: counts video frames received in the last 1s and reports them to the host periodically (for adaptive bitrate).
    private let recvFrameLock = NSLock()
    private var recvFrameCount = 0
    private var feedbackTimer: Timer?

    /// Connect-phase state machine: "Connect" → `connecting` (wait in the small window); the large session
    /// window opens only on a positive signal (host online / first frame). Timeout/failure → report the
    /// error in the small window; **never open a black session window**.
    private var connecting = false
    private var connectTimeoutTimer: Timer?
    /// Whether a relay presence frame arrived during this attempt (distinguishes "host offline" from "can't reach the relay").
    private var sawPeerPresence = false
    private static let connectTimeout: TimeInterval = 8
    /// Grace period when the host drops mid-session: if it hasn't recovered by then → treat the host as gone and return to the connect window (instead of sitting on a frozen picture).
    private var peerLostTimer: Timer?
    private static let peerLostGrace: TimeInterval = 1.5

    /// Starts the client (called by the top-level AppDelegate after a role is chosen).
    func start() {
        buildConnectWindow()
        buildSessionWindow()

        // Gesture diagnostics mode: run only the passive probe; don't connect or open the session window.
        if ProcessInfo.processInfo.environment["REMOTEMAC_GESTURE_PROBE"] == "1" {
            _ = keyCapture.ensureAccessibility()
            setConnectStatus(String(localized: "🔬 Gesture diagnostics — follow the terminal prompts and send back the log"))
            connectWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            GestureProbe.start()
            return
        }

        setupConnectionCallbacks()
        setupCaptures()
        loadConfigAndPrefill()

        connectWindow.center()
        connectWindow.makeKeyAndOrderFront(nil)
        // First use (no stored passphrase): focus the passphrase field; otherwise focus the remote code.
        let needsSecret = !secretFromConfig && secretField.stringValue.isEmpty
        connectWindow.makeFirstResponder(needsSecret || !codeField.isEnabled ? secretField : codeField)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Window construction

    private func buildConnectWindow() {
        connectWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 130),
                                 styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        connectWindow.title = String(localized: "RemoteMac — Connect")
        connectWindow.isReleasedWhenClosed = false
        guard let content = connectWindow.contentView else { return }

        // ‹ Switch role (top-left, left edge aligned with the input field)
        backButton = makeLinkLabel(String(localized: "‹ Switch role"), target: self, action: #selector(switchRoleTapped))
        content.addSubview(backButton)

        // One row: remote-code field (left) + "Connect" button (right)
        codeField = NSTextField(string: "")
        codeField.placeholderString = String(localized: "Room code")
        codeField.font = .monospacedSystemFont(ofSize: 16, weight: .bold)
        codeField.alignment = .center
        codeField.delegate = self   // Return-to-connect goes through the delegate (fires only on a real Return press, so it never auto-connects at launch)
        content.addSubview(codeField)

        hostPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        hostPopup.target = self
        hostPopup.action = #selector(hostSelectionChanged)
        hostPopup.isHidden = true
        content.addSubview(hostPopup)

        connectButton = NSButton(title: String(localized: "Connect"), target: self, action: #selector(connectTapped))
        connectButton.bezelStyle = .rounded
        content.addSubview(connectButton)

        // Input caption (below the field)
        captionLabel = NSTextField(labelWithString: String(localized: "Enter the Host’s room code"))
        captionLabel.font = .systemFont(ofSize: 11)
        captionLabel.textColor = .secondaryLabelColor
        captionLabel.alignment = .left
        content.addSubview(captionLabel)

        // Pairing passphrase (shown in the host window; remembered after first entry)
        secretField = NSTextField(string: "")
        secretField.placeholderString = String(localized: "Pairing secret")
        secretField.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        secretField.alignment = .center
        secretField.delegate = self
        content.addSubview(secretField)

        secretCaption = NSTextField(labelWithString: String(localized: "Shown in the Host window; remembered after connecting"))
        secretCaption.font = .systemFont(ofSize: 11)
        secretCaption.textColor = .secondaryLabelColor
        secretCaption.alignment = .left
        secretCaption.lineBreakMode = .byTruncatingMiddle   // the hint includes the host's name and can be long
        content.addSubview(secretCaption)

        // Status/hint: multi-line with wrapping; **grows the window only when non-empty** (stays compact otherwise).
        connectStatus = NSTextField(wrappingLabelWithString: "")
        connectStatus.font = .systemFont(ofSize: 11)
        connectStatus.textColor = .secondaryLabelColor
        connectStatus.alignment = .left
        connectStatus.isEditable = false
        connectStatus.isSelectable = false
        connectStatus.maximumNumberOfLines = 0
        connectStatus.lineBreakMode = .byWordWrapping
        content.addSubview(connectStatus)

        relayoutConnect(statusHeight: 0)   // initial compact layout
    }

    /// Compact layout: minimal window with no hint; grows as needed when there is one (statusHeight>0). Relayout keeps the window's **top edge fixed** (grows downward).
    private func relayoutConnect(statusHeight: CGFloat) {
        let w: CGFloat = 360, padX: CGFloat = 20, btnW: CGFloat = 76
        let backH: CGFloat = 18, rowH: CGFloat = 28, capH: CGFloat = 14
        let topPad: CGFloat = 12, gapBackRow: CGFloat = 12, gapRowCap: CGFloat = 6
        let gapCapStatus: CGFloat = statusHeight > 0 ? 9 : 0
        let gapCapRow2: CGFloat = 10, row2H: CGFloat = 24
        let bottomPad: CGFloat = 16
        let contentH = topPad + backH + gapBackRow + rowH + gapRowCap + capH
            + gapCapRow2 + row2H + gapRowCap + capH + gapCapStatus + statusHeight + bottomPad

        let topY = connectWindow.frame.maxY                 // keep the top edge fixed
        connectWindow.setContentSize(NSSize(width: w, height: contentH))
        connectWindow.setFrameOrigin(NSPoint(x: connectWindow.frame.origin.x, y: topY - connectWindow.frame.height))

        let backY = contentH - topPad - backH
        backButton.frame = NSRect(x: padX, y: backY, width: 110, height: backH)   // left edge exactly aligned with the field (labels have no inset)
        let rowY = backY - gapBackRow - rowH
        let fieldW = w - padX - btnW - 8 - padX
        codeField.frame = NSRect(x: padX, y: rowY, width: fieldW, height: rowH)
        hostPopup.frame = NSRect(x: padX - 2, y: rowY, width: fieldW + 4, height: rowH)
        connectButton.frame = NSRect(x: w - padX - btnW, y: rowY, width: btnW, height: rowH)
        let capY = rowY - gapRowCap - capH
        captionLabel.frame = NSRect(x: padX, y: capY, width: fieldW, height: capH)
        let row2Y = capY - gapCapRow2 - row2H
        secretField.frame = NSRect(x: padX, y: row2Y, width: fieldW, height: row2H)
        let cap2Y = row2Y - gapRowCap - capH
        secretCaption.frame = NSRect(x: padX, y: cap2Y, width: w - padX - padX, height: capH)
        connectStatus.frame = NSRect(x: padX, y: cap2Y - gapCapStatus - statusHeight, width: w - padX - padX, height: statusHeight)
    }

    /// Sets the status text and grows/shrinks the window to fit (empty string = shrink to compact). All status display goes through here.
    private func setConnectStatus(_ text: String, color: NSColor = .secondaryLabelColor) {
        connectStatus.stringValue = text
        connectStatus.textColor = color
        var h: CGFloat = 0
        if !text.isEmpty {
            let rect = (text as NSString).boundingRect(
                with: NSSize(width: CGFloat(320), height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: 11)])
            h = ceil(rect.height) + 2
        }
        relayoutConnect(statusHeight: h)
    }

    /// "Switch role": hide this side's windows and ask the top level to return to the role picker (AppDelegate stops this side).
    @objc private func switchRoleTapped() {
        connectWindow.orderOut(nil)
        sessionWindow.orderOut(nil)
        onSwitchRole?()
    }

    private func buildSessionWindow() {
        sessionWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1146, height: 480),
                                 styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        sessionWindow.title = "RemoteMac"
        sessionWindow.isReleasedWhenClosed = false
        sessionWindow.delegate = self
        controlView = RemoteControlView(frame: sessionWindow.contentView!.bounds)
        controlView.autoresizingMask = [.width, .height]
        sessionWindow.contentView?.addSubview(controlView)
        controlView.onInput = { [weak self] event in self?.sendInput(event) }

        // Centered status overlay: shows a hint while there's no picture (connecting / waiting / host not running, etc.); hidden on the first frame.
        let sw: CGFloat = 520, sh: CGFloat = 120
        sessionStatus = NSTextField(wrappingLabelWithString: "")
        sessionStatus.font = .systemFont(ofSize: 14, weight: .medium)
        sessionStatus.textColor = .white
        sessionStatus.backgroundColor = NSColor.black.withAlphaComponent(0.7)
        sessionStatus.drawsBackground = true
        sessionStatus.alignment = .center
        sessionStatus.isEditable = false
        sessionStatus.isSelectable = false
        let cb = sessionWindow.contentView!.bounds
        sessionStatus.frame = NSRect(x: (cb.width - sw) / 2, y: (cb.height - sh) / 2, width: sw, height: sh)
        sessionStatus.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        sessionWindow.contentView?.addSubview(sessionStatus)
    }

    // MARK: - Connect / session transitions

    @objc private func connectTapped() {
        if connecting { cancelConnecting(); return }   // clicking the same button while connecting = cancel
        guard !sessionWindow.isVisible else { return }   // ignore if already in a session
        guard let secret = resolveSecret() else {
            showConnectError(String(localized: "Enter the pairing secret (shown in the Host window)"))
            connectWindow.makeFirstResponder(secretField)
            return
        }
        attemptSecret = secret
        attemptHostID = nil
        let keys = PairingKeys(secret: secret)
        if let base = relayConfigBase {   // WAN
            let code = RoomCode.normalize(codeField.stringValue)   // strip spaces + uppercase to avoid case mismatches
            guard !code.isEmpty else { showConnectError(String(localized: "Enter a room code")); return }
            codeField.stringValue = code
            UserDefaults.standard.set(code, forKey: "remotemac.lastRoom")   // remember it to prefill next time
            beginConnecting()
            conn.reconnect(to: base.with(room: code), keys: keys)   // first connect and room changes both go through reconnect
            startFeedbackTimer()
        } else {                          // LAN: connect only to the host the user selected
            guard let host = selectedHost else {
                showConnectError(String(localized: "No Host found on the local network yet. Make sure RemoteMac is open in Host mode on the other Mac and that both are on the same network."))
                return
            }
            attemptHostID = host.id
            UserDefaults.standard.set(host.id, forKey: Self.lastHostKey)
            beginConnecting()
            conn.connect(to: host.endpoint, keys: keys)
        }
        // Note: do **not** call openSession() here. The session window opens only after **auth succeeds**
        // (onSessionReady) or the first frame arrives; on failure, connectTimedOut() / onAuthFailed report
        // the error in the small window.
    }

    // MARK: - LAN host list

    private var selectedHost: DiscoveredHost? {
        discoveredHosts.first { $0.id == selectedHostID }
    }

    /// List changed (main thread): rebuild the menu, keeping the current selection if possible; else preselect the last connected host; else the first.
    private func hostsChanged(_ hosts: [DiscoveredHost]) {
        discoveredHosts = hosts
        hostPopup.removeAllItems()
        guard !hosts.isEmpty else {
            hostPopup.addItem(withTitle: String(localized: "Searching for Hosts on the local network…"))
            hostPopup.isEnabled = false
            return
        }
        hostPopup.isEnabled = !connecting
        for host in hosts {
            let paired = Self.storedSecret(forHost: host.id, fallback: false) != nil
            hostPopup.addItem(withTitle: paired ? String(localized: "\(host.name)  ✓ Paired") : host.name)
        }
        let preferred = [selectedHostID, UserDefaults.standard.string(forKey: Self.lastHostKey)]
            .compactMap { $0 }.first { id in hosts.contains { $0.id == id } } ?? hosts[0].id
        let index = hosts.firstIndex { $0.id == preferred } ?? 0
        hostPopup.selectItem(at: index)
        selectHost(hosts[index].id)
    }

    @objc private func hostSelectionChanged() {
        let index = hostPopup.indexOfSelectedItem
        guard discoveredHosts.indices.contains(index) else { return }
        selectHost(discoveredHosts[index].id)
    }

    /// Selects a host; when the selection **changes**, prefill its pairing passphrase (clear it if none is stored, so we don't try another host's passphrase).
    private func selectHost(_ id: String) {
        guard id != selectedHostID else { return }
        selectedHostID = id
        guard !secretFromConfig else { return }
        secretField.stringValue = Self.storedSecret(forHost: id, fallback: true) ?? ""
        if let host = selectedHost {
            secretCaption.stringValue = secretField.stringValue.isEmpty
                ? String(localized: "Enter the secret shown on “\(host.name)”")
                : String(localized: "Pairing secret (remembered for “\(host.name)”)")
        }
    }

    /// Stored passphrase for a host. `fallback`: if nothing is stored for that host, fall back to the single entry older versions saved (upgrade migration).
    private static func storedSecret(forHost id: String, fallback: Bool) -> String? {
        if let s = try? PairingStore.load(.client(forHost: id)) { return s }
        return fallback ? (try? PairingStore.load(.client)) : nil
    }

    /// The configured passphrase wins; otherwise use the input field (only if non-empty after canonicalization).
    private func resolveSecret() -> String? {
        if secretFromConfig { return PairingSecret.configured() }
        let raw = secretField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return PairingSecret.canonical(raw).isEmpty ? nil : raw
    }

    // MARK: - Input forwarding / stuck-key prevention

    /// All input to the host goes through here (main thread): tracks held keys so releases can be sent on focus loss.
    private func sendInput(_ event: InputEvent) {
        heldInput.record(event)
        conn.send(event)
    }

    /// Sends releases for all keys/mouse buttons still held (on session window focus loss, app switch, or session end).
    @objc private func releaseHeldInput() {
        for event in heldInput.releaseAll() { conn.send(event) }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === sessionWindow else { return }
        releaseHeldInput()
    }

    /// Enters the "connecting" state: turns the button into Cancel, starts the timeout timer, and clears the previous picture state.
    private func beginConnecting() {
        connecting = true
        firstFrameReceived = false
        peerOnline = false
        sawPeerPresence = false
        sawTransportReady = false
        controlView.clear()
        connectButton.isEnabled = true       // stays clickable while connecting → acts as "Cancel"
        connectButton.title = String(localized: "Cancel")
        hostPopup.isEnabled = false   // can't change host while connecting
        if relayConfigBase != nil {
            setConnectStatus(String(localized: "Connecting…"))
        } else {
            let name = selectedHost?.name ?? String(localized: "Host")
            setConnectStatus(String(localized: "Connecting to “\(name)”…"))
        }
        connectTimeoutTimer?.invalidate()
        connectTimeoutTimer = Timer.scheduledTimer(withTimeInterval: ClientController.connectTimeout, repeats: false) { [weak self] _ in
            self?.connectTimedOut()
        }
    }

    /// Timed out without a positive signal → show a targeted failure hint based on why it failed, staying in the small window.
    private func connectTimedOut() {
        guard connecting else { return }
        let reason: String
        if relayConfigBase == nil {
            let name = selectedHost?.name ?? String(localized: "Host")
            reason = sawTransportReady
                ? String(localized: "Connected to “\(name)”, but pairing didn’t complete. Make sure it’s running with “Allow remote control” turned on.")
                : String(localized: "Can’t reach “\(name)”. Make sure it’s still running and on the same network as this Mac.")
        } else if sawPeerPresence {
            reason = peerOnline
                ? String(localized: "The Host is online, but pairing didn’t complete (poor network?). Please try again.")
                : String(localized: "The Host is offline. Make sure RemoteMac is open on it with “Allow remote control” turned on, and that the room code matches.")
        } else {
            reason = String(localized: "Can’t reach the relay. Check your network or the relay address (~/.remotemac/relay.conf).")
        }
        failConnect(reason)
    }

    /// "Cancel" while connecting: stop this attempt and return to idle (the user can enter a code and connect again).
    private func cancelConnecting() {
        conn.stop()
        feedbackTimer?.invalidate(); feedbackTimer = nil
        endConnecting()
        setConnectStatus(String(localized: "Cancelled"))
    }

    /// Connection failed: stop the connection, reset the button, show the error in red (stay in the small window; don't open the session window).
    private func failConnect(_ reason: String) {
        conn.stop()
        feedbackTimer?.invalidate(); feedbackTimer = nil
        endConnecting()
        showConnectError(reason)
    }

    private func showConnectError(_ text: String) {
        setConnectStatus(text, color: .systemRed)
    }

    /// Leaves the "connecting" state (called on both success and failure): resets the button and stops the timeout timer.
    private func endConnecting() {
        connecting = false
        hostPopup.isEnabled = !discoveredHosts.isEmpty
        connectTimeoutTimer?.invalidate(); connectTimeoutTimer = nil
        connectButton.isEnabled = true
        connectButton.title = String(localized: "Connect")
    }

    /// Return in the remote-code field = click Connect. Fires only on a real Return press, so it never auto-connects at launch (unlike a default-button keyEquivalent).
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            connectTapped()
            return true
        }
        return false
    }

    /// Opens the large session window, **only once, on a positive signal while connecting** (host online / first frame).
    /// After `endConnecting()`, `connecting=false`, so a second call is a no-op (idempotent).
    private func openSession() {
        guard connecting else { return }
        endConnecting()
        connectWindow.orderOut(nil)
        sessionWindow.center()
        sessionWindow.makeKeyAndOrderFront(nil)
        sessionWindow.makeFirstResponder(controlView)
        NSApp.activate(ignoringOtherApps: true)
        updateSessionOverlay()                       // show "receiving picture…" based on known state, or hide if the picture is already up
        if !firstFrameReceived { startNoVideoTimer() }
    }

    /// Refreshes the overlay based on whether the picture is up and whether the host is online.
    private func updateSessionOverlay() {
        guard sessionStatus != nil else { return }
        if firstFrameReceived { sessionStatus.isHidden = true; return }
        sessionStatus.isHidden = false
        if peerOnline {
            sessionStatus.stringValue = String(localized: "The Host is online, receiving picture…")
        } else {
            let code = codeField.stringValue
            sessionStatus.stringValue = relayConfigBase != nil
                ? String(localized: "The Host is offline. On the Host Mac, open RemoteMac → choose Host → turn on “Allow remote control”.\n(Room code: \(code))")
                : String(localized: "The Host is offline. On the Host Mac, open RemoteMac → choose Host → turn on “Allow remote control”.")
        }
    }

    /// If there's still no picture N seconds after connecting: host "online but no picture" = most likely a permission/passphrase issue; show a targeted hint.
    private func startNoVideoTimer() {
        noVideoTimer?.invalidate()
        noVideoTimer = Timer.scheduledTimer(withTimeInterval: ClientController.noVideoTimeout, repeats: false) { [weak self] _ in
            guard let self, !self.firstFrameReceived, self.peerOnline else { return }
            self.sessionStatus.stringValue = String(localized: "The Host is online but no picture arrives. On the Host, check:\n① Screen Recording is granted (System Settings › Privacy & Security; restart RemoteMac after granting)\n② RemoteMac is running normally (try toggling “Allow remote control” once)")
        }
    }

    /// First frame received → hide the overlay (call on the main thread).
    private func onFirstVideoFrame() {
        guard !firstFrameReceived else { return }
        firstFrameReceived = true
        noVideoTimer?.invalidate(); noVideoTimer = nil
        sessionStatus.isHidden = true
    }

    /// User closed the session window → disconnect and return to the connect window (don't quit the app).
    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === sessionWindow else { return }
        // Use the pre-teardown state to give the connect window a meaningful hint (is the host online?) rather than a generic "disconnected".
        let lastStatus = firstFrameReceived ? "" : (peerOnline ? String(localized: "The Host is online but no picture arrived (check Screen Recording / the pairing secret)") : String(localized: "The Host is offline"))
        teardownSession()
        setConnectStatus(lastStatus)
        connectWindow.makeKeyAndOrderFront(nil)
        connectWindow.makeFirstResponder(codeField)
    }

    /// Host dropped (passive exit): stop the connection, return to the connect window, and show the reason,
    /// instead of sitting on a frozen picture.
    /// Triggered by peerLostTimer (WAN, after the presence=false grace period) or a LAN direct-connection drop.
    private func leaveSession(reason: String) {
        teardownSession()
        sessionWindow.orderOut(nil)
        setConnectStatus(reason, color: .systemOrange)
        connectWindow.makeKeyAndOrderFront(nil)
        connectWindow.makeFirstResponder(codeField)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Cleans up session connections/timers/playback/state in one place (back to a clean "not connected").
    /// Whether the window was already sized to the picture's aspect ratio this session (once per session; after that, respect manual resizing).
    private var windowSizedToVideo = false

    /// On the first frame, size the session window to the picture's aspect ratio (at most 85% of the screen's visible area) to avoid large black bars when aspect-fitting.
    private func sizeWindowToVideoIfNeeded() {
        guard !windowSizedToVideo, !RemoteControlView.fillHeightMode,
              controlView.videoSize.width > 0, controlView.videoSize.height > 0,
              let screen = sessionWindow.screen ?? NSScreen.main else { return }
        windowSizedToVideo = true
        let area = screen.visibleFrame
        let video = controlView.videoSize
        let maxContent = sessionWindow.contentRect(forFrameRect: area).size
        let scale = min(maxContent.width * 0.85 / video.width, maxContent.height * 0.85 / video.height, 1)
        let content = NSSize(width: (video.width * scale).rounded(), height: (video.height * scale).rounded())
        var frame = sessionWindow.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: area.midX - frame.width / 2, y: area.midY - frame.height / 2)
        sessionWindow.setFrame(frame, display: true, animate: false)
    }

    private func teardownSession() {
        windowSizedToVideo = false
        releaseHeldInput()   // send releases first (best effort while the link is still up; the host also releases them when the session ends)
        conn.stop()
        feedbackTimer?.invalidate(); feedbackTimer = nil
        noVideoTimer?.invalidate(); noVideoTimer = nil
        peerLostTimer?.invalidate(); peerLostTimer = nil
        endConnecting()
        audioPlayer.reset()
        controlView.clear()
        firstFrameReceived = false
        peerOnline = false
    }

    /// Host presence went offline mid-session → start the grace timer; if it doesn't recover in time (host really quit or refreshed its code), return to the connect window.
    private func startPeerLostTimer() {
        peerLostTimer?.invalidate()
        peerLostTimer = Timer.scheduledTimer(withTimeInterval: ClientController.peerLostGrace, repeats: false) { [weak self] _ in
            guard let self, !self.peerOnline, self.sessionWindow.isVisible else { return }
            self.leaveSession(reason: String(localized: "The Host went offline (it quit or refreshed its room code). Please connect again."))
        }
    }

    // MARK: - Connection callbacks / capture

    /// Connection callback (on the internal queue) → main thread. Records which attempt the callback belongs
    /// to and drops it on the main thread if the user has since cancelled/reconnected, so a late
    /// "auth succeeded/disconnected" from the previous attempt can't affect the new one.
    private func onMainIfCurrent(_ body: @escaping () -> Void) {
        let epoch = conn.callbackEpoch
        DispatchQueue.main.async { [weak self] in
            guard let self, self.conn.isCurrent(epoch) else { return }
            body()
        }
    }

    private func setupConnectionCallbacks() {
        conn.onStateChange = { [weak self] text in
            self?.onMainIfCurrent { self?.setConnectStatus(text) }
        }
        // Transport ready (TCP reached the host/relay): record it so the timeout error can tell "can't connect" from "connected but no picture".
        conn.onReady = { [weak self] in
            self?.onMainIfCurrent { self?.sawTransportReady = true }
        }
        // Auth succeeded = positive signal: open the session window; passphrase is correct → save it to the Keychain (prefill next time).
        conn.onSessionReady = { [weak self] in
            self?.onMainIfCurrent {
                guard let self else { return }
                if !self.secretFromConfig, let secret = self.attemptSecret {
                    // LAN stores per host ID (each host has its own); WAN stores a single entry.
                    let account: PairingStore.Account = self.attemptHostID.map { .client(forHost: $0) } ?? .client
                    if (try? PairingStore.load(account)) != secret { PairingStore.save(secret, account) }
                    if self.relayConfigBase == nil { self.hostsChanged(self.discoveredHosts) }   // refresh the "Paired" marks
                }
                self.peerOnline = true
                self.openSession()
                self.updateSessionOverlay()
            }
        }
        // Auth failed (wrong passphrase / relay rejected the token): while connecting → error in the small window; in session → back to the small window. Reconnect is already stopped, so no endless retries.
        conn.onAuthFailed = { [weak self] reason in
            self?.onMainIfCurrent {
                guard let self else { return }
                if self.connecting {
                    self.failConnect(reason)
                    self.connectWindow.makeFirstResponder(self.secretField)
                } else if self.sessionWindow.isVisible {
                    self.leaveSession(reason: reason)
                }
            }
        }
        // Host presence reported by the relay. Drives these cases:
        //  (1) connecting + online → open the session window (positive signal); (2) connecting + offline → wait in the small window;
        //  (3) in session + dropped → start the grace timer, return to the connect window on timeout (host quit); (4) in session + back online → cancel the grace timer and resume.
        conn.onPeerPresence = { [weak self] present in
            self?.onMainIfCurrent {
                guard let self else { return }
                self.sawPeerPresence = true
                self.peerOnline = present
                if present {
                    self.peerLostTimer?.invalidate(); self.peerLostTimer = nil
                    // Online only means the peer is on the relay; opening the session window waits for auth success (onSessionReady).
                    if self.connecting { self.setConnectStatus(String(localized: "The Host is online, verifying the pairing secret…")); return }
                    self.updateSessionOverlay()
                } else {
                    if self.connecting {
                        self.setConnectStatus(String(localized: "The Host isn’t online yet, waiting for it…"))
                    } else if self.sessionWindow.isVisible {
                        self.firstFrameReceived = false
                        self.controlView.clear()           // don't leave a frozen picture
                        self.sessionStatus.isHidden = false
                        self.sessionStatus.stringValue = String(localized: "The Host disconnected…")
                        self.startPeerLostTimer()
                    }
                }
            }
        }
        conn.onAudioPacket = { [weak self] packet in self?.audioPlayer.play(packet) }
        conn.onDisconnect = { [weak self] in
            guard let self else { return }
            self.audioPlayer.reset()
            self.onMainIfCurrent {
                self.firstFrameReceived = false
                self.controlView.clear()
                if self.relayConfigBase == nil {
                    // LAN: direct connection dropped = host is gone (no relay to reconnect through).
                    self.peerOnline = false
                    if self.sessionWindow.isVisible { self.leaveSession(reason: String(localized: "The Host disconnected")) }
                    // On LAN, failing to find the host while connecting doesn't trigger this callback; connectTimedOut covers it.
                } else {
                    // WAN: our link to the relay dropped → auto-reconnect to the relay after 2s; **leave peerOnline alone**.
                    // Host presence is decided only by presence frames (link down ≠ peer quit); the relay resends presence after reconnecting.
                    if self.sessionWindow.isVisible {
                        self.sessionStatus.isHidden = false
                        self.sessionStatus.stringValue = String(localized: "Connection lost, reconnecting…")
                        self.startNoVideoTimer()
                    }
                }
            }
        }
        conn.onClipboard = { [weak self] text in
            self?.onMainIfCurrent { self?.clipboardSync.applyRemote(text) }
        }
        conn.onPacket = { [weak self] packet in
            guard let self else { return }
            // Ack on receipt (on the connection queue, without waiting for the main thread): the host uses this to detect queuing on the link and decide whether to skip frames.
            self.conn.sendFrameAck(pts: packet.pts)
            self.recvFrameLock.lock(); self.recvFrameCount += 1; self.recvFrameLock.unlock()
            guard let sample = self.builder.build(from: packet) else {
                // Can't decode (joined mid-stream before a keyframe / packet loss or reordering) → request a keyframe
                // (rate-limited to 0.5s), so recovery takes one frame instead of a full keyframe interval.
                self.conn.requestKeyframe()
                NSLog("[RemoteMac-Client] Failed to rebuild CMSampleBuffer (pts=\(packet.pts), key=\(packet.isKeyframe)); requested a keyframe")
                return
            }
            self.onMainIfCurrent {
                self.onFirstVideoFrame()        // mark picture as up + hide the overlay
                self.openSession()              // idempotent: first frame while connecting = positive signal → open the window; no-op if already in session
                self.controlView.enqueue(sample)
                self.sizeWindowToVideoIfNeeded()
            }
        }
    }

    private func setupCaptures() {
        // Two-way clipboard sync.
        clipboardSync.onLocalChange = { [weak self] text in self?.conn.sendClipboard(text) }
        clipboardSync.start()

        // System keyboard / gesture capture (consumed and forwarded only while the session window is focused).
        accessibilityTrusted = keyCapture.ensureAccessibility()
        if !accessibilityTrusted {
            setConnectStatus(String(localized: "Tip: to pass keyboard shortcuts through, grant Accessibility in System Settings › Privacy & Security, then restart"))
        }
        keyCapture.shouldCapture = { [weak self] in self?.isRemoteActive ?? false }
        keyCapture.onKey = { [weak self] event in self?.sendInput(event) }
        keyCapture.start()

        gestureCapture.shouldCapture = { [weak self] in self?.isRemoteActive ?? false }
        gestureCapture.onSwitchSpace = { [weak self] left in self?.sendInput(.switchSpace(left: left)) }
        gestureCapture.onVerticalGesture = { [weak self] up in self?.sendInput(.missionControl(up: up)) }
        // App switched away (the tap swallows Cmd+Tab, but clicking the Dock/notifications etc. still switches) → send releases.
        NotificationCenter.default.addObserver(self, selector: #selector(releaseHeldInput),
                                               name: NSApplication.didResignActiveNotification, object: nil)
        gestureCapture.start()
    }

    private func loadConfigAndPrefill() {
        if PairingSecret.configured() != nil {
            secretFromConfig = true
            secretField.stringValue = ""
            secretField.placeholderString = String(localized: "Read from configuration")
            secretField.isEnabled = false
            secretCaption.stringValue = String(localized: "Fixed pairing secret (from Settings or configuration)")
        } else {
            secretFromConfig = false
            secretField.stringValue = (try? PairingStore.load(.client)) ?? ""
        }
        if let relay = RelayConfig.load() {
            NSLog("[RemoteMac] Client WAN mode → relay %@:%d (end-to-end encrypted)", relay.host, Int(relay.port))
            relayConfigBase = relay
            captionLabel.stringValue = String(localized: "Enter the Host’s room code")
            // The remote code is dynamic (shown in the host window): prefill the last one used; if config pins a code (REMOTEMAC_ROOM), use that.
            let lastUsed = UserDefaults.standard.string(forKey: "remotemac.lastRoom") ?? ""
            codeField.stringValue = relay.room.isEmpty ? lastUsed : relay.room
        } else {
            relayConfigBase = nil
            captionLabel.stringValue = String(localized: "Choose a Host on your network")
            codeField.isHidden = true
            codeField.isEnabled = false
            hostPopup.isHidden = false
            hostsChanged([])
            hostBrowser.onChange = { [weak self] hosts in self?.hostsChanged(hosts) }
            hostBrowser.start()
        }
    }

    // MARK: - Misc

    private func startFeedbackTimer() {
        guard feedbackTimer == nil else { return }
        let t = Timer(timeInterval: 1.0, target: self, selector: #selector(sendFeedbackTick), userInfo: nil, repeats: true)
        RunLoop.main.add(t, forMode: .common)
        feedbackTimer = t
    }
    @objc private func sendFeedbackTick() {
        recvFrameLock.lock(); let n = recvFrameCount; recvFrameCount = 0; recvFrameLock.unlock()
        conn.sendFeedback(fps: Double(n))
    }

    /// Whether remote control is "active": the app is frontmost, the **session window** is key, and the video view is first responder.
    /// The last condition matters: while typing a code in the connect window the field is first responder, so the keyboard isn't consumed.
    private var isRemoteActive: Bool {
        guard NSApp.isActive, sessionWindow?.isKeyWindow ?? false else { return false }
        return sessionWindow?.firstResponder === controlView
    }

    /// Stops everything (called by the top-level AppDelegate on quit).
    func stop() {
        keyCapture.stop()
        gestureCapture.stop()
        audioPlayer.stop()
        clipboardSync.stop()
        feedbackTimer?.invalidate()
        connectTimeoutTimer?.invalidate()
        peerLostTimer?.invalidate()
        hostBrowser.stop()
        conn.stop()
    }
    /// The client isn't resident: closing the connect window = quit the app (closing the session window just returns to the connect window; see windowWillClose).
    var staysResidentOnWindowClose: Bool { false }
}
