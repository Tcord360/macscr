import Cocoa

/// macscr's own explanation of the Screen Recording permission, shown instead of
/// macOS's prompt (which can't be customized).
enum ScreenPermission {
    static var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// - Parameter updatedTo: the new version, when shown right after an update.
    @MainActor
    static func showAlert(updatedTo version: String? = nil) {
        NSApp.activate()
        let alert = NSAlert()
        if let version {
            alert.messageText = "\(AppDefaults.appName) was updated to \(version). Please turn Screen Recording back on."
        } else {
            alert.messageText = "\(AppDefaults.appName) needs Screen Recording permission"
        }
        alert.informativeText = """
        1. Click Open System Settings (Privacy & Security → Screen & System Audio Recording).

        2. If \(AppDefaults.appName) is already in the list, select it and click − to remove it. That entry belongs to an older version, so it no longer works, even if it's switched on.

        3. Click +, choose \(AppDefaults.appName) from your Applications folder, and make sure it's switched on.

        4. Quit and reopen \(AppDefaults.appName) when macOS asks.
        """ + (version != nil ? "\n\nYour settings were kept." : "")
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
