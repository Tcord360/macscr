import Cocoa
import Carbon.HIToolbox

/// System-wide hotkey via Carbon's RegisterEventHotKey (no Accessibility permission needed).
final class HotKeyManager {
    var onTrigger: (() -> Void)?
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private(set) var registered: Shortcut?

    init() {
        MainActor.assumeIsolated {
            MenuWatcher.install()
            MenuWatcher.manager = self
        }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            // Already on the main thread: run now, so it also works while a menu is open.
            manager.fire()
            return noErr
        }, 1, &spec, selfPtr, &handlerRef)
    }

    private var lastFired: TimeInterval = 0

    /// Runs the shortcut's action once, even if both the system-wide hotkey and the
    /// menu key monitor see the same key press.
    func fire() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFired > 0.3 else { return }
        lastFired = now
        MainActor.assumeIsolated { MenuWatcher.closeOpenMenus() }
        onTrigger?()
    }

    @discardableResult
    func register(_ shortcut: Shortcut) -> Bool {
        unregister()
        let id = EventHotKeyID(signature: OSType(0x4D53_4352), id: 1) // 'MSCR'
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.carbonModifiers, id,
                                         GetApplicationEventTarget(), 0, &hotKeyRef)
        if status == noErr { registered = shortcut }
        return status == noErr
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        registered = nil
    }
}

/// Keeps track of this app's open menus (like a dropdown in Settings), so the capture
/// shortcut can close them and open the overlay straight away instead of waiting.
@MainActor
enum MenuWatcher {
    private static var installed = false
    private static var open: [NSMenu] = []
    private static var keyMonitor: Any?

    static func install() {
        guard !installed else { return }
        installed = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            MainActor.assumeIsolated {
                if !open.contains(where: { $0 === menu }) { open.append(menu) }
            }
        }
        nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            MainActor.assumeIsolated { open.removeAll { $0 === menu } }
        }
        // While one of our menus is open it takes the keyboard, and the system-wide
        // shortcut may not come through: catch the shortcut here too.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                guard !open.isEmpty, let manager, let shortcut = manager.registered,
                      shortcut.matches(event) else { return event }
                manager.fire()
                return nil
            }
        }
    }

    /// The manager that owns the capture shortcut.
    static weak var manager: HotKeyManager?

    static func closeOpenMenus() {
        let menus = open
        open.removeAll()
        menus.forEach { $0.cancelTrackingWithoutAnimation() }
    }
}
