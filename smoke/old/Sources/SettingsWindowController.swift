import Cocoa

/// macscr's Settings window (the controls themselves are in SettingsViewController).
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let content = SettingsViewController(embedded: false)

    init() {
        let window = NSWindow(contentViewController: content)
        window.title = "macscr Settings  ·  \(Updater.shared.displayVersion)"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func stopRecording() {
        content.stopRecording()
    }

    func windowWillClose(_ notification: Notification) {
        stopRecording()
    }
}
