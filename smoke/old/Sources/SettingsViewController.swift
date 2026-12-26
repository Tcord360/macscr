import Cocoa

/// Button that records a keyboard shortcut when clicked.
final class ShortcutRecorderButton: NSButton {
    var onChange: ((Shortcut) -> Void)?
    var shortcut: Shortcut { didSet { updateTitle() } }
    /// Capture shortcuts need ⌘/⌥/⌃ (or an F-key). The confirm key can be any key.
    private let requiresModifier: Bool
    private var monitor: Any?

    init(shortcut: Shortcut, requiresModifier: Bool) {
        self.shortcut = shortcut
        self.requiresModifier = requiresModifier
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        action = #selector(toggleRecording)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 130).isActive = true
        updateTitle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func updateTitle() {
        title = monitor == nil ? shortcut.displayString : "Type shortcut…"
    }

    @objc private func toggleRecording() {
        monitor == nil ? startRecording() : stopRecording()
    }

    private func startRecording() {
        NotificationCenter.default.post(name: Settings.recordingStateChanged, object: true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            self.handle(event)
            return nil
        }
        updateTitle()
    }

    func stopRecording() {
        guard let m = monitor else { return }
        NSEvent.removeMonitor(m)
        monitor = nil
        updateTitle()
        NotificationCenter.default.post(name: Settings.recordingStateChanged, object: false)
    }

    private func handle(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection(Shortcut.relevantModifiers)
        if event.keyCode == 53 && mods.isEmpty {   // Esc cancels recording
            stopRecording()
            return
        }
        if requiresModifier {
            guard !mods.subtracting(.shift).isEmpty || KeyNames.isFunctionKey(event.keyCode) else {
                NSSound.beep()
                return
            }
        }
        let new = Shortcut(keyCode: UInt32(event.keyCode),
                           modifierFlags: mods.rawValue,
                           keyLabel: KeyNames.label(for: event))
        shortcut = new
        stopRecording()
        onChange?(new)
    }
}

/// Button that records a single key to hold: ⇧, ⌃ or an ordinary key.
final class HoldKeyRecorderButton: NSButton {
    var onChange: ((HoldKey) -> Void)?
    var key: HoldKey { didSet { updateTitle() } }
    private var monitor: Any?

    init(key: HoldKey) {
        self.key = key
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        action = #selector(toggleRecording)
        widthAnchor.constraint(greaterThanOrEqualToConstant: 130).isActive = true
        updateTitle()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func updateTitle() {
        title = monitor != nil ? "Press a key…" : key == .shift ? "⇧ Shift" : key.label
    }

    @objc private func toggleRecording() {
        guard monitor == nil else { return stopRecording() }
        NotificationCenter.default.post(name: Settings.recordingStateChanged, object: true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            self.handle(event)
            return nil
        }
        updateTitle()
    }

    func stopRecording() {
        guard let m = monitor else { return }
        NSEvent.removeMonitor(m)
        monitor = nil
        updateTitle()
        NotificationCenter.default.post(name: Settings.recordingStateChanged, object: false)
    }

    private func handle(_ event: NSEvent) {
        let new: HoldKey
        if event.type == .flagsChanged {
            let mods = event.modifierFlags.intersection(Shortcut.relevantModifiers)
            if mods.isEmpty { return }                      // a key was let go
            guard let match = [HoldKey.shift, .control].first(where: { $0.flags == mods }) else {
                NSSound.beep()                              // ⌘ searches and ⌥ selects text
                return
            }
            new = match
        } else if event.keyCode == 53 {                     // Esc cancels
            return stopRecording()
        } else if UInt32(event.keyCode) == Settings.confirmKey.keyCode {
            NSSound.beep()                                  // that key already confirms
            return
        } else {
            new = HoldKey(keyCode: UInt32(event.keyCode), modifierFlags: 0, label: KeyNames.label(for: event))
        }
        key = new
        stopRecording()
        onChange?(new)
    }
}

/// The settings controls. Shown in macscr's Settings window, and as the Screenshots page of
/// MacMod's Settings (`embedded`: no Launch at Login / menu bar icon rows, MacMod's has its own).
final class SettingsViewController: NSViewController {
    private let embedded: Bool
    private let enabledBox = NSButton(checkboxWithTitle: "Enabled (shortcut is active)", target: nil, action: nil)
    private let loginBox = NSButton(checkboxWithTitle: "Launch at login", target: nil, action: nil)
    private let iconBox = NSButton(checkboxWithTitle: "Show menu bar icon", target: nil, action: nil)

    private let shortcutRecorder = ShortcutRecorderButton(shortcut: Settings.shortcut, requiresModifier: true)

    private let instaBox = NSButton(checkboxWithTitle: "Insta Snap: capture as soon as you let go of the trackpad",
                                    target: nil, action: nil)
    private let confirmRecorder = ShortcutRecorderButton(shortcut: Settings.confirmKey, requiresModifier: false)
    private let confirmReset = NSButton(title: "Reset to ↩", target: nil, action: nil)
    private let confirmHelp = NSTextField(labelWithString: "Press this key to save/copy the selection.")

    private let suggestBox = NSButton(checkboxWithTitle: "Snap suggestions: click an outlined area to capture it",
                                      target: nil, action: nil)
    private let suggestHelp = NSTextField(wrappingLabelWithString:
        "Outlines windows and the photos, videos and cards in them. In Mission Control, click a window to capture all of it at full size. You can still drag your own area.")

    private let modeControl = NSSegmentedControl(labels: ["Rectangle", "Freeform"],
                                                 trackingMode: .selectOne, target: nil, action: nil)
    private let modeHelp = NSTextField(labelWithString: "")
    private let searchControl = NSSegmentedControl(labels: ["Google Lens", "Siri (Visual Look Up)"],
                                                   trackingMode: .selectOne, target: nil, action: nil)
    private let searchHelp = NSTextField(wrappingLabelWithString: "")

    private let recordKeyRecorder = HoldKeyRecorderButton(key: Settings.recordKey)
    private let recordHelp = NSTextField(wrappingLabelWithString: "")

    private let textHelp = NSTextField(wrappingLabelWithString: "")

    private let copyBox = NSButton(checkboxWithTitle: "Copy to clipboard", target: nil, action: nil)
    private let saveBox = NSButton(checkboxWithTitle: "Save to folder", target: nil, action: nil)
    private let folderLabel = NSTextField(labelWithString: "")
    private let chooseButton = NSButton(title: "Choose…", target: nil, action: nil)

    private let note = NSTextField(wrappingLabelWithString: "")

    private var observer: NSObjectProtocol?

    init(embedded: Bool) {
        self.embedded = embedded
        super.init(nibName: nil, bundle: nil)
        title = "Screenshots"
    }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 400))
        buildUI()
        refresh()
        observer = NotificationCenter.default.addObserver(forName: Settings.didChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopRecording()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        return l
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.spacing = 8
        s.alignment = .centerY
        return s
    }

    private func buildUI() {
        let content = view

        for (box, sel) in [(enabledBox, #selector(toggleEnabled)), (loginBox, #selector(toggleLogin)),
                           (iconBox, #selector(toggleIcon)), (instaBox, #selector(toggleInsta)),
                           (suggestBox, #selector(toggleSuggestions)),
                           (copyBox, #selector(toggleCopy)), (saveBox, #selector(toggleSave))] {
            box.target = self
            box.action = sel
        }

        shortcutRecorder.onChange = { Settings.shortcut = $0 }
        let shortcutReset = NSButton(title: "Reset to ⇧⌘S", target: self, action: #selector(resetShortcut))

        confirmRecorder.onChange = { Settings.confirmKey = $0 }
        confirmReset.target = self
        confirmReset.action = #selector(resetConfirm)
        confirmHelp.textColor = .secondaryLabelColor
        confirmHelp.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        folderLabel.lineBreakMode = .byTruncatingMiddle
        folderLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 280).isActive = true
        folderLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chooseButton.target = self
        chooseButton.action = #selector(chooseFolder)

        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        searchControl.target = self
        searchControl.action = #selector(searchChanged)
        recordKeyRecorder.onChange = { Settings.recordKey = $0 }
        let recordReset = NSButton(title: "Reset to ⇧", target: self, action: #selector(resetRecordKey))
        for help in [modeHelp, suggestHelp, searchHelp, recordHelp, textHelp] {
            help.textColor = .secondaryLabelColor
            help.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        }
        suggestHelp.preferredMaxLayoutWidth = 360
        searchHelp.preferredMaxLayoutWidth = 360
        recordHelp.preferredMaxLayoutWidth = 360
        textHelp.preferredMaxLayoutWidth = 360

        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.preferredMaxLayoutWidth = 360

        let empty = NSGridCell.emptyContentView
        let generalRows: [[NSView]] = embedded
            ? [[label("General"), enabledBox]]
            : [[label("General"), enabledBox], [empty, loginBox], [empty, iconBox]]
        let grid = NSGridView(views: generalRows + [
            [label("Shortcut"), row([shortcutRecorder, shortcutReset])],      // 3
            [label("Selection"), modeControl],                                // 4
            [empty, modeHelp],                                                // 5
            [label("Capture"), instaBox],                                     // 7
            [empty, row([confirmRecorder, confirmReset])],                    // 8
            [empty, confirmHelp],                                             // 9
            [empty, suggestBox],
            [empty, suggestHelp],
            [label("⌘ Search"), searchControl],                               // 10
            [empty, searchHelp],                                              // 11
            [label("Record video"), row([recordKeyRecorder, recordReset])],   // 12
            [empty, recordHelp],                                              // 13
            [label("⌥ Select text"), textHelp],
            [label("Output"), copyBox],                                       // 14
            [empty, saveBox],                                                 // 15
            [empty, row([folderLabel, chooseButton])],                        // 16
            [empty, note],                                                    // 17
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.yPlacement = .center
        grid.rowSpacing = 8
        grid.columnSpacing = 12
        let shift = generalRows.count - 3
        for i in [3, 4, 6, 9, 11, 13, 15, 16, 19] { grid.row(at: i + shift).topPadding = 14 }
        grid.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(grid)

        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])
    }

    private func refresh() {
        enabledBox.state = Settings.enabled ? .on : .off
        loginBox.state = LoginItem.isEnabled ? .on : .off
        iconBox.state = Settings.showMenuBarIcon ? .on : .off

        shortcutRecorder.shortcut = Settings.shortcut

        let insta = Settings.instaSnap
        instaBox.state = insta ? .on : .off
        suggestBox.state = Settings.snapSuggestions ? .on : .off
        confirmRecorder.shortcut = Settings.confirmKey
        confirmRecorder.isEnabled = !insta
        confirmReset.isEnabled = !insta
        confirmHelp.textColor = insta ? .tertiaryLabelColor : .secondaryLabelColor
        confirmHelp.stringValue = insta
            ? "Turn off Insta Snap to confirm with a key (default ↩) and adjust the box first."
            : "Press this key to save/copy the selection. Drag inside the box to move it."

        let freeform = Settings.selectionMode == .freeform
        modeControl.selectedSegment = freeform ? 1 : 0
        modeHelp.stringValue = freeform
            ? "Draw any shape; when you let go the ends are joined. The outside is transparent."
            : "Drag a rectangle."

        let lens = Settings.searchProvider == .googleLens
        searchControl.selectedSegment = lens ? 0 : 1
        searchHelp.stringValue = lens
            ? "Hold ⌘ when you let go of the selection to search it with Google Lens. Results open in a chat window where you can ask follow-up questions."
            : "Hold ⌘ when you let go of the selection to open it in Visual Look Up (Siri knowledge, Live Text, translate)."

        recordKeyRecorder.key = Settings.recordKey
        recordHelp.stringValue = "Hold \(Settings.recordKey.label) when you let go of the selection to record that area, or while double-clicking to record the whole screen. Stop with \(Settings.shortcut.displayString) or the timer at the top of the screen. Recordings have no sound and are always saved in the folder below."
        textHelp.stringValue = Settings.recordKey == .option
            ? "⌥ is your record key. Pick another one above to use ⌥ for selecting text."
            : "Press ⌥ while the screen is dimmed to highlight all text. Drag over the words you want and press ⌘C. Press ⌥ again to go back."

        copyBox.state = Settings.copyToClipboard ? .on : .off
        let save = Settings.saveToFolder
        saveBox.state = save ? .on : .off
        folderLabel.stringValue = (Settings.saveFolder.path as NSString).abbreviatingWithTildeInPath

        if !Settings.copyToClipboard && !save {
            note.stringValue = "Copy and Save are both off, so screenshots won't be kept anywhere."
            note.textColor = .systemRed
        } else if embedded {
            note.stringValue = "Double-click for the whole screen. Tap empty space, Esc, right-click or \(Settings.shortcut.displayString) again to close."
            note.textColor = .secondaryLabelColor
        } else if !Settings.showMenuBarIcon {
            note.stringValue = "The menu bar icon is hidden. Open macscr again (Applications or Spotlight) to get back here."
            note.textColor = .secondaryLabelColor
        } else {
            note.stringValue = "Double-click for the whole screen. Tap empty space, Esc, right-click or \(Settings.shortcut.displayString) again to close. Open macscr again any time to show this window."
            note.textColor = .secondaryLabelColor
        }
    }

    func stopRecording() {
        shortcutRecorder.stopRecording()
        confirmRecorder.stopRecording()
        recordKeyRecorder.stopRecording()
    }

    // MARK: Actions

    @objc private func toggleEnabled() { Settings.enabled = (enabledBox.state == .on) }
    @objc private func toggleLogin() { LoginItem.set(loginBox.state == .on) }
    @objc private func toggleIcon() { Settings.showMenuBarIcon = (iconBox.state == .on) }
    @objc private func toggleInsta() { Settings.instaSnap = (instaBox.state == .on) }
    @objc private func toggleSuggestions() { Settings.snapSuggestions = (suggestBox.state == .on) }
    @objc private func modeChanged() {
        Settings.selectionMode = modeControl.selectedSegment == 1 ? .freeform : .rectangle
    }

    @objc private func searchChanged() {
        Settings.searchProvider = searchControl.selectedSegment == 1 ? .siri : .googleLens
    }

    @objc private func toggleCopy() { Settings.copyToClipboard = (copyBox.state == .on) }
    @objc private func toggleSave() { Settings.saveToFolder = (saveBox.state == .on) }

    @objc private func resetShortcut() {
        shortcutRecorder.stopRecording()
        Settings.shortcut = .defaultCapture
    }

    @objc private func resetConfirm() {
        confirmRecorder.stopRecording()
        Settings.confirmKey = .defaultConfirm
    }

    @objc private func resetRecordKey() {
        recordKeyRecorder.stopRecording()
        Settings.recordKey = .shift
    }

    @objc private func chooseFolder() {
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.directoryURL = Settings.saveFolder
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            Settings.saveFolder = url
        }
    }
}
