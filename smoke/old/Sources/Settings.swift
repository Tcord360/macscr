import Cocoa
import Carbon.HIToolbox

struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifierFlags: UInt
    var keyLabel: String

    static let relevantModifiers: NSEvent.ModifierFlags = [.command, .shift, .option, .control]

    /// Default capture shortcut: ⇧⌘S
    static let defaultCapture = Shortcut(
        keyCode: UInt32(kVK_ANSI_S),
        modifierFlags: NSEvent.ModifierFlags([.command, .shift]).rawValue,
        keyLabel: "S"
    )

    /// Default confirm key (used when Insta Snap is off): Return
    static let defaultConfirm = Shortcut(keyCode: UInt32(kVK_Return), modifierFlags: 0, keyLabel: "↩")

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifierFlags) }

    var carbonModifiers: UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.shift)   { m |= UInt32(shiftKey) }
        if flags.contains(.option)  { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        return m
    }

    var displayString: String {
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option)  { s += "⌥" }
        if flags.contains(.shift)   { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        return s + keyLabel
    }

    func matches(_ event: NSEvent, ignoring ignored: NSEvent.ModifierFlags = []) -> Bool {
        let mods = event.modifierFlags.intersection(Shortcut.relevantModifiers).subtracting(ignored).rawValue
        guard mods == NSEvent.ModifierFlags(rawValue: modifierFlags).subtracting(ignored).rawValue else { return false }
        if UInt32(event.keyCode) == keyCode { return true }
        // Treat the keypad Enter key the same as Return.
        return keyCode == UInt32(kVK_Return) && event.keyCode == UInt16(kVK_ANSI_KeypadEnter)
    }
}

/// A single key you hold down: ⇧, ⌃ or any ordinary key. (⌘ searches, ⌥ selects text;
/// ⌥ still works for people who picked it before.)
struct HoldKey: Codable, Equatable {
    var keyCode: UInt32?          // nil for a modifier
    var modifierFlags: UInt       // 0 for an ordinary key
    var label: String

    static let shift = HoldKey(keyCode: nil, modifierFlags: NSEvent.ModifierFlags.shift.rawValue, label: "⇧")
    static let option = HoldKey(keyCode: nil, modifierFlags: NSEvent.ModifierFlags.option.rawValue, label: "⌥")
    static let control = HoldKey(keyCode: nil, modifierFlags: NSEvent.ModifierFlags.control.rawValue, label: "⌃")

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifierFlags) }
}

enum KeyNames {
    static let special: [UInt16: String] = [
        36: "↩", 76: "⌤", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 117: "⌦",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        115: "Home", 119: "End", 116: "PgUp", 121: "PgDn",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19",
    ]

    static func isFunctionKey(_ code: UInt16) -> Bool {
        special[code].map { $0.hasPrefix("F") } ?? false
    }

    static func label(for event: NSEvent) -> String {
        if let s = special[event.keyCode] { return s }
        let chars = event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers ?? "?"
        return chars.uppercased()
    }
}

enum SelectionMode: String {
    case rectangle, freeform
}

enum SearchProvider: String {
    case googleLens, siri

    var displayName: String {
        switch self {
        case .googleLens: return "Google Lens"
        case .siri: return "Visual Look Up"
        }
    }
}

enum Settings {
    static let didChange = Notification.Name("MacscrSettingsDidChange")
    static let recordingStateChanged = Notification.Name("MacscrRecordingStateChanged")

    private static var defaults: UserDefaults { AppDefaults.store }

    static func registerDefaults() {
        defaults.register(defaults: [
            "enabled": true,
            "instaSnap": true,
            "snapSuggestions": true,
            "copyToClipboard": true,
            "saveToFolder": false,
            "showMenuBarIcon": true,
        ])
    }

    private static func shortcut(forKey key: String, fallback: Shortcut) -> Shortcut {
        if let data = defaults.data(forKey: key),
           let s = try? JSONDecoder().decode(Shortcut.self, from: data) { return s }
        return fallback
    }

    private static func setShortcut(_ s: Shortcut, forKey key: String) {
        defaults.set(try? JSONEncoder().encode(s), forKey: key)
        notify()
    }

    private static func setBool(_ value: Bool, forKey key: String) {
        defaults.set(value, forKey: key)
        notify()
    }

    /// Global shortcut that starts a capture.
    static var shortcut: Shortcut {
        get { shortcut(forKey: "shortcut", fallback: .defaultCapture) }
        set { setShortcut(newValue, forKey: "shortcut") }
    }

    /// Key that saves/copies the selection when Insta Snap is off.
    static var confirmKey: Shortcut {
        get { shortcut(forKey: "confirmKey", fallback: .defaultConfirm) }
        set { setShortcut(newValue, forKey: "confirmKey") }
    }

    /// Held while letting go of the selection (or double-clicking) to record video.
    static var recordKey: HoldKey {
        get {
            if let data = defaults.data(forKey: "recordKey"),
               let k = try? JSONDecoder().decode(HoldKey.self, from: data) { return k }
            return .shift
        }
        set {
            defaults.set(try? JSONEncoder().encode(newValue), forKey: "recordKey")
            notify()
        }
    }

    /// Whether the capture shortcut is active.
    static var enabled: Bool {
        get { defaults.bool(forKey: "enabled") }
        set { setBool(newValue, forKey: "enabled") }
    }

    /// Capture immediately when the mouse/trackpad is released.
    static var instaSnap: Bool {
        get { defaults.bool(forKey: "instaSnap") }
        set { setBool(newValue, forKey: "instaSnap") }
    }

    /// Outline windows, photos, cards etc. that you can capture with one click.
    static var snapSuggestions: Bool {
        get { defaults.bool(forKey: "snapSuggestions") }
        set { setBool(newValue, forKey: "snapSuggestions") }
    }

    static var copyToClipboard: Bool {
        get { defaults.bool(forKey: "copyToClipboard") }
        set { setBool(newValue, forKey: "copyToClipboard") }
    }

    static var saveToFolder: Bool {
        get { defaults.bool(forKey: "saveToFolder") }
        set { setBool(newValue, forKey: "saveToFolder") }
    }

    static var showMenuBarIcon: Bool {
        get { defaults.bool(forKey: "showMenuBarIcon") }
        set { setBool(newValue, forKey: "showMenuBarIcon") }
    }

    /// Rectangle drag, or freeform lasso that closes itself when released.
    static var selectionMode: SelectionMode {
        get { SelectionMode(rawValue: defaults.string(forKey: "selectionMode") ?? "") ?? .rectangle }
        set { defaults.set(newValue.rawValue, forKey: "selectionMode"); notify() }
    }

    /// What holding ⌘ while selecting does.
    static var searchProvider: SearchProvider {
        get { SearchProvider(rawValue: defaults.string(forKey: "searchProvider") ?? "") ?? .googleLens }
        set { defaults.set(newValue.rawValue, forKey: "searchProvider"); notify() }
    }

    static var saveFolder: URL {
        get {
            if let p = defaults.string(forKey: "saveFolder") {
                return URL(fileURLWithPath: p, isDirectory: true)
            }
            return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        }
        set {
            defaults.set(newValue.path, forKey: "saveFolder")
            notify()
        }
    }

    static func notify() {
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
