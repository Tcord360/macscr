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
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData else { return noErr }
            let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
            manager.hotKeyPressed(at: event.map { GetEventTime($0) } ?? ProcessInfo.processInfo.systemUptime)
            return noErr
        }, 1, &spec, selfPtr, &handlerRef)
    }

    private var lastFired: TimeInterval = 0

    /// Runs the shortcut's action for a key press at `time` (seconds since startup).
    /// In some menus macOS delivers the hotkey right away, in others only once the menu
    /// closes, and `MenuWatcher` sees the same press too: whichever comes second is dropped.
    func hotKeyPressed(at time: TimeInterval) {
        guard time > lastFired + 0.25 else { return }
        lastFired = ProcessInfo.processInfo.systemUptime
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

/// Makes the capture shortcut work while a menu or dropdown is open, in any app.
///
/// macOS doesn't deliver system-wide hotkeys until the menu closes. So after a click, this
/// looks whether a menu is on screen, and only while one is, checks the shortcut's keys
/// itself. (Needs no extra permission, and does nothing the rest of the time.)
@MainActor
enum MenuWatcher {
    /// The manager that owns the capture shortcut.
    static weak var manager: HotKeyManager?

    private static var installed = false
    private static var monitors: [Any] = []
    private static var ownMenus: [NSMenu] = []
    private static var timer: Timer?
    private static var ticks = 0
    private static var wasDown = false

    static func install() {
        guard !installed else { return }
        installed = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            MainActor.assumeIsolated {
                if !ownMenus.contains(where: { $0 === menu }) { ownMenus.append(menu) }
                watch()
            }
        }
        nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { note in
            guard let menu = note.object as? NSMenu else { return }
            MainActor.assumeIsolated { ownMenus.removeAll { $0 === menu } }
        }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { _ in
            MainActor.assumeIsolated { lookForMenuSoon() }
        }) { monitors.append(m) }
    }

    /// Closes this app's own open menus.
    static func closeOwnMenus() {
        let menus = ownMenus
        ownMenus.removeAll()
        menus.forEach { $0.cancelTrackingWithoutAnimation() }
    }

    private static func lookForMenuSoon() {
        guard manager?.registered != nil else { return }
        for delay in [0.15, 0.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated {
                    if timer == nil, isMenuOnScreen { watch() }
                }
            }
        }
    }

    private static var isMenuOnScreen: Bool {
        if !ownMenus.isEmpty { return true }
        let menuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { $0[kCGWindowLayer as String] as? Int == menuLayer }
    }

    private static func watch() {
        guard timer == nil else { return }
        ticks = 0
        wasDown = shortcutIsDown
        let t = Timer(timeInterval: 1.0 / 50, repeats: true) { _ in
            MainActor.assumeIsolated { tick() }
        }
        RunLoop.main.add(t, forMode: .common)       // also runs while our own menu is open
        timer = t
    }

    private static func tick() {
        ticks += 1
        let down = shortcutIsDown
        let pressed = down && !wasDown
        wasDown = down
        if pressed { manager?.hotKeyPressed(at: ProcessInfo.processInfo.systemUptime) }
        if ticks % 25 == 0, !isMenuOnScreen {
            timer?.invalidate()
            timer = nil
        }
    }

    private static var shortcutIsDown: Bool {
        guard let shortcut = manager?.registered,
              CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(shortcut.keyCode)) else { return false }
        let mods = NSEvent.ModifierFlags(rawValue: UInt(CGEventSource.flagsState(.combinedSessionState).rawValue))
        return mods.intersection(Shortcut.relevantModifiers) == shortcut.flags
    }
}
