import Cocoa
import ServiceManagement

enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func set(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = on ? "Couldn't turn on Launch at Login" : "Couldn't turn off Launch at Login"
            alert.informativeText = "\(error.localizedDescription)\n\nTip: move macscr to your Applications folder first."
            NSApp.activate()
            alert.runModal()
        }
        if on && SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
        Settings.notify()
    }
}
