import AppKit

/// The Settings window (app menu ▸ Settings… / ⌘, and the Host's menu bar menu). Edits
/// `AppSettings` and the remembered launch role. Every change is saved at once; most are read
/// when a role starts, so a footer offers to restart RemoteMac. A setting that a `REMOTEMAC_*`
/// environment variable overrides is shown disabled with the variable's name.
final class SettingsWindowController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    static let shared = SettingsWindowController()

    private var window: NSWindow!
    private var rolePopup: NSPopUpButton!
    private var networkPopup: NSPopUpButton!
    private var relayField: NSTextField!
    private var relayNote: NSTextField!
    private var secretField: NSTextField!
    private var scrollSlider: NSSlider!
    private var scrollValue: NSTextField!
    private var bitratePopup: NSPopUpButton!
    private var resolutionPopup: NSPopUpButton!
    private var adaptiveBox: NSButton!
    private var keepAwakeBox: NSButton!
    private var fillHeightBox: NSButton!
    private var smoothBox: NSButton!
    private var restartButton: NSButton!

    private static let bitrateChoices = [2, 3, 4, 5, 7, 10, 15, 20].map { $0 * 1_000_000 }
    private static let resolutionChoices = [0, 2560, 1920, 1440, 1280]

    @objc func show(_ sender: Any? = nil) {
        if window == nil { build() }
        load()
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Layout

    private func build() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = String(localized: "RemoteMac Settings")
        window.isReleasedWhenClosed = false
        window.delegate = self

        rolePopup = popup([String(localized: "Ask every time"), String(localized: "Host"), String(localized: "Controller")],
                          #selector(roleChanged))
        networkPopup = popup([String(localized: "Local network"), String(localized: "Relay server")], #selector(networkChanged))

        relayField = NSTextField(string: "")
        relayField.placeholderString = "relay.example.com:7777"
        relayField.delegate = self
        relayField.widthAnchor.constraint(equalToConstant: 260).isActive = true
        relayNote = note("")

        secretField = NSTextField(string: "")
        secretField.placeholderString = String(localized: "None: use the generated secret")
        secretField.delegate = self
        secretField.widthAnchor.constraint(equalToConstant: 260).isActive = true

        scrollSlider = NSSlider(value: 1, minValue: AppSettings.scrollScaleRange.lowerBound,
                                maxValue: AppSettings.scrollScaleRange.upperBound,
                                target: self, action: #selector(scrollChanged))
        scrollSlider.widthAnchor.constraint(equalToConstant: 200).isActive = true
        scrollValue = NSTextField(labelWithString: "")
        scrollValue.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let scrollRow = NSStackView(views: [scrollSlider, scrollValue])

        bitratePopup = popup([], #selector(bitrateChanged))
        resolutionPopup = popup(Self.resolutionChoices.map(Self.resolutionTitle), #selector(resolutionChanged))
        adaptiveBox = checkbox(String(localized: "Lower the bitrate automatically when the connection struggles"), #selector(adaptiveChanged))
        keepAwakeBox = checkbox(String(localized: "Keep this Mac awake while the Host runs"), #selector(keepAwakeChanged))
        fillHeightBox = checkbox(String(localized: "Fill the window height and pan at the edges"), #selector(fillHeightChanged))
        smoothBox = checkbox(String(localized: "Smoother video (adds 25–160 ms of latency)"), #selector(smoothChanged))

        var rows: [[NSView]] = []
        var headerRows: [Int] = []
        func section(_ title: String) {
            let l = NSTextField(labelWithString: title)
            l.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
            headerRows.append(rows.count)
            rows.append([l, NSGridCell.emptyContentView])
        }
        func row(_ label: String?, _ control: NSView, _ variables: [AppSettings.Variable] = []) {
            rows.append([label.map { NSTextField(labelWithString: $0) } ?? NSGridCell.emptyContentView, control])
            if let v = variables.first(where: AppSettings.isOverridden) {
                setEnabled(control, false)
                rows.append([NSGridCell.emptyContentView, note(String(localized: "Set by the environment variable \(v.rawValue)"))])
            }
        }

        section(String(localized: "General"))
        row(String(localized: "Open RemoteMac as:"), rolePopup, [.role])
        section(String(localized: "Connection"))
        row(String(localized: "Connect over:"), networkPopup, [.lan, .relay])
        row(String(localized: "Relay address:"), relayField, [.lan, .relay])
        rows.append([NSGridCell.emptyContentView, relayNote])
        row(String(localized: "Fixed pairing secret:"), secretField, [.secret])
        rows.append([NSGridCell.emptyContentView,
                     note(String(localized: "Replaces the generated secret. Enter the same long, random value on both Macs."))])
        section(String(localized: "Host"))
        row(String(localized: "Scroll speed:"), scrollRow, [.scrollScale])
        row(String(localized: "Video bitrate over a relay:"), bitratePopup, [.wanBitrate])
        row(String(localized: "Maximum resolution over a relay:"), resolutionPopup, [.wanMaxDimension])
        row(nil, adaptiveBox, [.adaptive])
        row(nil, keepAwakeBox, [.keepAwake])
        rows.append([NSGridCell.emptyContentView,
                     note(String(localized: "Stops idle sleep of the Mac and its display, so you can still connect and the picture keeps moving. Closing the lid or choosing Sleep still sleeps."))])
        section(String(localized: "Controller"))
        row(nil, fillHeightBox, [.fillHeight])
        row(nil, smoothBox, [.smooth])

        let grid = NSGridView(views: rows)
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        // Section headers span both columns and start at the left edge, with space above.
        for i in headerRows {
            let r = grid.row(at: i)
            grid.mergeCells(inHorizontalRange: NSRange(location: 0, length: 2), verticalRange: NSRange(location: i, length: 1))
            r.cell(at: 0).xPlacement = .leading
            if i > 0 { r.topPadding = 10 }
        }

        let footer = note(String(localized: "Most changes take effect after RemoteMac restarts."))
        restartButton = NSButton(title: String(localized: "Restart RemoteMac"), target: self, action: #selector(restart))
        restartButton.isEnabled = false

        let content = NSView()
        for v in [grid, footer, restartButton!] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            footer.leadingAnchor.constraint(equalTo: grid.leadingAnchor),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: restartButton.leadingAnchor, constant: -12),
            footer.centerYAnchor.constraint(equalTo: restartButton.centerYAnchor),
            restartButton.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
            restartButton.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 20),
            restartButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])
        window.contentView = content
    }

    private func popup(_ titles: [String], _ action: Selector) -> NSPopUpButton {
        let p = NSPopUpButton(frame: .zero, pullsDown: false)
        p.addItems(withTitles: titles)
        p.target = self
        p.action = action
        return p
    }

    private func checkbox(_ title: String, _ action: Selector) -> NSButton {
        NSButton(checkboxWithTitle: title, target: self, action: action)
    }

    private func note(_ text: String) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        l.textColor = .secondaryLabelColor
        l.preferredMaxLayoutWidth = 340
        return l
    }

    private func setEnabled(_ view: NSView, _ enabled: Bool) {
        if let c = view as? NSControl { c.isEnabled = enabled }
        view.subviews.forEach { setEnabled($0, enabled) }
    }

    private static func resolutionTitle(_ v: Int) -> String {
        v == 0 ? String(localized: "Native") : String(localized: "\(String(v)) pixels on the long side")
    }

    private static func bitrateTitle(_ bps: Int) -> String {
        let mbps = Double(bps) / 1_000_000
        let text = mbps == mbps.rounded() ? String(Int(mbps)) : String(format: "%.1f", mbps)
        return bps == AppSettings.defaultWANBitrate ? String(localized: "\(text) Mbps (default)") : String(localized: "\(text) Mbps")
    }

    // MARK: - Values

    /// Fills the controls from the current settings (the environment may override some).
    private func load() {
        switch AppDelegate.launchRole {
        case .host: rolePopup.selectItem(at: 1)
        case .client: rolePopup.selectItem(at: 2)
        case nil: rolePopup.selectItem(at: 0)
        }

        let relay = RelayConfig.load()
        networkPopup.selectItem(at: relay != nil || (AppSettings.useRelay && !AppSettings.isOverridden(.lan)) ? 1 : 0)
        relayField.stringValue = AppSettings.env(.relay) ?? AppSettings.relayAddress
        secretField.stringValue = AppSettings.env(.secret) ?? AppSettings.fixedSecret
        if AppSettings.isOverridden(.secret) { secretField.stringValue = "••••••••" }
        updateRelayState()

        scrollSlider.doubleValue = AppSettings.scrollScale
        updateScrollValue()

        let bitrate = AppSettings.wanBitrate
        let bitrates = Self.bitrateChoices.contains(bitrate) ? Self.bitrateChoices : (Self.bitrateChoices + [bitrate]).sorted()
        bitratePopup.removeAllItems()
        for bps in bitrates {
            bitratePopup.addItem(withTitle: Self.bitrateTitle(bps))
            bitratePopup.lastItem?.tag = bps
        }
        bitratePopup.selectItem(withTag: bitrate)

        let maxDim = AppSettings.wanMaxDimension
        if !Self.resolutionChoices.contains(maxDim) {
            resolutionPopup.addItem(withTitle: Self.resolutionTitle(maxDim))
        }
        resolutionPopup.selectItem(withTitle: Self.resolutionTitle(maxDim))

        adaptiveBox.state = AppSettings.adaptiveBitrate ? .on : .off
        keepAwakeBox.state = AppSettings.keepAwake ? .on : .off
        fillHeightBox.state = AppSettings.fillHeight ? .on : .off
        smoothBox.state = AppSettings.smoothPlayback ? .on : .off
    }

    private func updateRelayState() {
        let overridden = AppSettings.isOverridden(.lan) || AppSettings.isOverridden(.relay)
        let useRelay = networkPopup.indexOfSelectedItem == 1
        relayField.isEnabled = useRelay && !overridden
        let address = relayField.stringValue.trimmingCharacters(in: .whitespaces)
        if !useRelay {
            relayNote.stringValue = String(localized: "The Macs find each other on the same network.")
            relayNote.textColor = .secondaryLabelColor
        } else if address.isEmpty || RelayConfig.isValidAddress(address) {
            relayNote.stringValue = String(localized: "Both Macs must use the same relay. See the README to run one.")
            relayNote.textColor = .secondaryLabelColor
        } else {
            relayNote.stringValue = String(localized: "Enter the address as host:port, for example relay.example.com:7777.")
            relayNote.textColor = .systemRed
        }
    }

    private func updateScrollValue() {
        scrollValue.stringValue = String(format: "%.2f×", scrollSlider.doubleValue)
    }

    private func changed() { restartButton.isEnabled = true }

    // MARK: - Actions

    @objc private func roleChanged() {
        switch rolePopup.indexOfSelectedItem {
        case 1: AppLifecycle.savedRole = .host
        case 2: AppLifecycle.savedRole = .client
        default: AppLifecycle.savedRole = nil
        }
        changed()
    }

    @objc private func networkChanged() {
        AppSettings.useRelay = networkPopup.indexOfSelectedItem == 1
        updateRelayState()
        changed()
    }

    @objc private func scrollChanged() {
        // Snap to quarter steps so 1.00× is easy to hit again.
        let v = (scrollSlider.doubleValue * 4).rounded() / 4
        scrollSlider.doubleValue = v
        AppSettings.scrollScale = v
        updateScrollValue()
        changed()
    }

    @objc private func bitrateChanged() {
        AppSettings.wanBitrate = bitratePopup.selectedTag()
        changed()
    }

    @objc private func resolutionChanged() {
        let i = resolutionPopup.indexOfSelectedItem
        if i >= 0 && i < Self.resolutionChoices.count { AppSettings.wanMaxDimension = Self.resolutionChoices[i] }
        changed()
    }

    @objc private func adaptiveChanged() { AppSettings.adaptiveBitrate = adaptiveBox.state == .on; changed() }
    /// Takes effect at once (a running Host observes it), so no restart is offered.
    @objc private func keepAwakeChanged() { AppSettings.keepAwake = keepAwakeBox.state == .on }
    @objc private func fillHeightChanged() { AppSettings.fillHeight = fillHeightBox.state == .on; changed() }
    @objc private func smoothChanged() { AppSettings.smoothPlayback = smoothBox.state == .on; changed() }

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSTextField) === relayField { updateRelayState() }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        saveTextFields()
    }

    func windowWillClose(_ notification: Notification) {
        saveTextFields()
    }

    /// Saves the text fields: an invalid relay address is not saved (the note shows why).
    private func saveTextFields() {
        if relayField.isEnabled {
            let address = relayField.stringValue.trimmingCharacters(in: .whitespaces)
            if (address.isEmpty || RelayConfig.isValidAddress(address)) && address != AppSettings.relayAddress {
                AppSettings.relayAddress = address
                changed()
            }
        }
        if secretField.isEnabled {
            let secret = secretField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if secret != AppSettings.fixedSecret {
                AppSettings.fixedSecret = secret
                changed()
            }
        }
    }

    @objc private func restart() {
        saveTextFields()
        AppLifecycle.relaunch()
    }
}
