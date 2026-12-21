import Cocoa
import Carbon

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var loginMenuItem: NSMenuItem!
    private var enabledMenuItem: NSMenuItem!

    private let hotKey = HotKeyManager()
    private var registeredShortcut: Shortcut?
    private var lastFailedShortcut: Shortcut?
    private var isRecordingShortcut = false

    private var capture: CaptureController?
    private var settingsWindow: SettingsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Settings.registerDefaults()
        setupMainMenu()
        setupStatusItem()

        hotKey.onTrigger = { [weak self] in
            Task { @MainActor in self?.startCapture() }
        }
        updateHotKey()

        let nc = NotificationCenter.default
        nc.addObserver(forName: Settings.didChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.updateHotKey()
                self?.updateStatusItem()
            }
        }
        nc.addObserver(forName: Settings.recordingStateChanged, object: nil, queue: .main) { [weak self] note in
            let recording = (note.object as? Bool) ?? false
            Task { @MainActor in
                self?.isRecordingShortcut = recording
                self?.updateHotKey()
            }
        }

        let justUpdated = CommandLine.arguments.contains("--updated")

        if !ScreenPermission.isGranted {
            // Our own explanation instead of macOS's prompt (one popup, even after an update).
            ScreenPermission.showAlert(updatedTo: justUpdated ? Updater.shared.displayVersion : nil)
        } else if justUpdated {
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = "macscr was updated"
            alert.informativeText = "You're now on \(Updater.shared.displayVersion). Your settings were kept."
            alert.runModal()
        }

        if !justUpdated && !launchedAsLoginItem() {
            // Opening the app yourself shows Settings; starting at login stays quiet.
            openSettings()
        }
    }

    /// Quitting (or updating) while recording saves the video first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard ScreenRecorder.shared.isBusy else { return .terminateNow }
        Task {
            await ScreenRecorder.shared.stopAndWait()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Opening the app again (Finder, Spotlight, Dock) shows Settings — this is how
    /// you get back in when the menu bar icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return false
    }

    private func launchedAsLoginItem() -> Bool {
        if let event = NSAppleEventManager.shared().currentAppleEvent,
           event.eventID == AEEventID(kAEOpenApplication),
           event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem) {
            return true
        }
        // Fallback: login item enabled and the Mac only just started.
        return LoginItem.isEnabled && ProcessInfo.processInfo.systemUptime < 180
    }

    // MARK: Hotkey

    private func updateHotKey() {
        let wanted: Shortcut? = (Settings.enabled && !isRecordingShortcut) ? Settings.shortcut : nil
        if wanted == registeredShortcut { return }

        hotKey.unregister()
        registeredShortcut = nil
        guard let shortcut = wanted else { return }

        if hotKey.register(shortcut) {
            registeredShortcut = shortcut
            lastFailedShortcut = nil
        } else if shortcut != lastFailedShortcut {
            lastFailedShortcut = shortcut
            let alert = NSAlert()
            alert.messageText = "Couldn't use \(shortcut.displayString)"
            alert.informativeText = "Another app may already be using this shortcut. Pick a different one in macscr Settings."
            NSApp.activate()
            alert.runModal()
        }
    }

    // MARK: Menus

    private func setupMainMenu() {
        // Not visible (menu bar app), but makes ⌘W / ⌘Q work in the Settings window.
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit macscr", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        NSApp.mainMenu = main
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "camera.viewfinder",
                                           accessibilityDescription: "macscr")

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false

        loginMenuItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        loginMenuItem.target = self
        menu.addItem(loginMenuItem)

        enabledMenuItem = NSMenuItem(title: "", action: #selector(toggleEnabled), keyEquivalent: "")
        enabledMenuItem.target = self
        menu.addItem(enabledMenuItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let updateItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        updateItem.toolTip = "Installed: \(Updater.shared.displayVersion)"
        menu.addItem(updateItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit macscr", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        statusItem.menu = menu
        updateStatusItem()
    }

    private func updateStatusItem() {
        statusItem.isVisible = Settings.showMenuBarIcon
        loginMenuItem.state = LoginItem.isEnabled ? .on : .off
        enabledMenuItem.state = Settings.enabled ? .on : .off
        enabledMenuItem.title = "Enabled (\(Settings.shortcut.displayString))"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        updateStatusItem()
    }

    @objc private func toggleLogin() {
        LoginItem.set(!LoginItem.isEnabled)
    }

    @objc private func toggleEnabled() {
        Settings.enabled.toggle()
    }

    @objc private func checkForUpdates() {
        Updater.shared.checkForUpdates()
    }

    @objc private func openSettings() {
        if settingsWindow == nil { settingsWindow = SettingsWindowController() }
        NSApp.activate()
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Capture

    private func startCapture() {
        // While recording, the shortcut stops the recording.
        if ScreenRecorder.shared.isBusy {
            ScreenRecorder.shared.stop()
            return
        }
        // Pressing the shortcut again while capturing closes the capture (like Esc).
        if let running = capture {
            running.cancel()
            return
        }
        settingsWindow?.stopRecording()
        let controller = CaptureController()
        controller.onFinish = { [weak self] in self?.capture = nil }
        capture = controller
        Task { await controller.start() }
    }
}
