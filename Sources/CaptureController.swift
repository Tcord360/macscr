import Cocoa
import QuartzCore
import ScreenCaptureKit

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// A selection: a rectangle, or a freeform lasso (closed when released).
enum SelectionShape {
    case rect(NSRect)
    case lasso([NSPoint])

    var bounds: NSRect {
        switch self {
        case .rect(let r):
            return r
        case .lasso(let pts):
            guard let first = pts.first else { return .zero }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in pts {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
    }

    func path(closed: Bool = true) -> CGPath {
        switch self {
        case .rect(let r):
            return CGPath(rect: r, transform: nil)
        case .lasso(let pts):
            let path = CGMutablePath()
            guard let first = pts.first else { return path }
            path.move(to: first)
            for p in pts.dropFirst() { path.addLine(to: p) }
            if closed { path.closeSubpath() }
            return path
        }
    }

    var isUsable: Bool {
        let b = bounds
        guard b.width >= 3, b.height >= 3 else { return false }
        if case .lasso(let pts) = self { return pts.count >= 3 }
        return true
    }

    func contains(_ p: NSPoint) -> Bool {
        switch self {
        case .rect(let r): return r.insetBy(dx: -1, dy: -1).contains(p)
        case .lasso: return path().contains(p, using: .evenOdd)
        }
    }

    func offsetBy(dx: CGFloat, dy: CGFloat) -> SelectionShape {
        switch self {
        case .rect(let r): return .rect(r.offsetBy(dx: dx, dy: dy))
        case .lasso(let pts): return .lasso(pts.map { NSPoint(x: $0.x + dx, y: $0.y + dy) })
        }
    }
}

/// What happens with the selection, depending on the key held when you let go.
enum CaptureAction {
    case screenshot, search, record
}

/// Freezes every screen (by grabbing a still of each one), dims it, and lets
/// the user drag out a selection.
///
/// While capturing, macscr is active and the pointer is macOS's own crosshair.
@MainActor
final class CaptureController {
    var onFinish: (() -> Void)?

    private struct Display {
        let frame: NSRect        // global Cocoa coordinates (origin bottom-left of main screen)
        let scale: CGFloat
        let image: CGImage
        let window: NSWindow
        let view: OverlayView
    }

    private enum Drag {
        case none
        case creatingRect(anchor: NSPoint)
        case creatingLasso
        case moving(original: SelectionShape, mouseStart: NSPoint)

        var isCreating: Bool {
            switch self {
            case .creatingRect, .creatingLasso: return true
            default: return false
            }
        }
        var isActive: Bool {
            if case .none = self { return false }
            return true
        }
    }

    private var displays: [Display] = []
    private var cursor: NSPoint = .zero                          // where the pointer is, global coords
    private var selection: (index: Int, shape: SelectionShape)?  // global coords
    private var drag: Drag = .none
    private var lastClickPoint: NSPoint?
    private var pendingExit: MainLoop.Job?
    private var armed = CaptureAction.screenshot                 // what this selection is for
    private var selectingText = false                            // ⌥: Live Text instead of the box
    private var textPicker: TextPicker?
    private var lastTextSwitch: TimeInterval = 0
    private var recordKeyDown = false                            // record key is down (if it isn't a modifier)
    private var currentFlags: NSEvent.ModifierFlags = []

    private var suggestions: [Int: [SnapSuggestions.Area]] = [:]             // per display, global coords
    private var selectedWindow: CGWindowID?                      // the selection is this window in Mission Control
    private var capturingWindow = false

    private var instaSnap = true
    private var freeform = false
    private var searchProvider = SearchProvider.googleLens
    private var confirmKey = Shortcut.defaultConfirm
    private var recordKey = HoldKey.shift
    private var captureShortcut = Shortcut.defaultCapture

    private var monitor: Any?
    private var pollTimer: Timer?
    private var buttonDown = false                               // left button, as handled so far
    private var missedTicks = 0
    private var lastPress: TimeInterval = 0
    private var pressesSeen: UInt32 = 0                          // how many presses macOS counted and we handled
    private var unseenTicks = 0
    private var ignoreClicksBefore: TimeInterval = 0
    private var lastRelease: TimeInterval = 0
    private var sawButtonUp = true                               // since the last release
    private var lastPressWasPolled = false
    private var escTicks = 0
    private var lastMoveEvent: TimeInterval = 0
    private var activeObservers: [NSObjectProtocol] = []
    private var finished = false
    private var cancelRequested = false

    /// Closes the capture without taking a screenshot (Esc or the capture shortcut).
    func cancel() {
        if displays.isEmpty {
            cancelRequested = true      // still grabbing the screens; stop when that's done
        } else {
            finish(with: nil, scale: 1, action: .screenshot)
        }
    }

    // MARK: Start / finish

    func start() {
        guard ScreenPermission.isGranted else {
            ScreenPermission.showAlert()
            onFinish?()
            return
        }

        // Get the search ready while you select, so ⌘-release opens results right away.
        switch Settings.searchProvider {
        case .googleLens: LensBrowser.prewarm()
        case .siri: LookUpPanel.prewarm()
        }

        Self.captureAllScreens { result in
            switch result {
            case .success(let shots):
                self.show(shots)
            case .failure:
                LensBrowser.discardPrewarmed()
                LookUpPanel.discardPrewarmed()
                self.showPermissionAlert()
                self.onFinish?()
            }
        }
    }

    /// Opens the overlay with the frozen screens.
    private func show(_ shots: [(NSScreen, CGImage)]) {
        guard !shots.isEmpty, !cancelRequested else {
            LensBrowser.discardPrewarmed()
            LookUpPanel.discardPrewarmed()
            onFinish?()
            return
        }

        let openWindows = Settings.snapSuggestions ? SnapSuggestions.windowsOnScreen() : nil

        // An open menu is in the frozen picture now, so it can close.
        MenuWatcher.closeOwnMenus()

        instaSnap = Settings.instaSnap
        freeform = Settings.selectionMode == .freeform
        searchProvider = Settings.searchProvider
        confirmKey = Settings.confirmKey
        recordKey = Settings.recordKey
        captureShortcut = Settings.shortcut
        cursor = NSEvent.mouseLocation
        currentFlags = NSEvent.modifierFlags

        // Activate macscr so it can turn the pointer into a crosshair. Its other
        // windows are tucked away first so Settings doesn't jump to the front.
        activateForCapture()
        for (screen, image) in shots {
            let window = OverlayWindow(contentRect: screen.frame, styleMask: .borderless,
                                       backing: .buffered, defer: false)
            window.setFrame(screen.frame, display: false)
            window.isReleasedWhenClosed = false
            window.animationBehavior = .none      // no macOS "window opening" zoom: appear instantly, full size
            window.level = .screenSaver           // above the menu bar and Dock
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            window.acceptsMouseMovedEvents = true

            let view = OverlayView(frame: NSRect(origin: .zero, size: screen.frame.size),
                                   image: image, scale: screen.backingScaleFactor)
            // The text selection view goes next to `view`, which hosts its own layers.
            let container = NSView(frame: view.frame)
            container.addSubview(view)
            window.contentView = container
            window.orderFrontRegardless()
            displays.append(Display(frame: screen.frame, scale: screen.backingScaleFactor,
                                    image: image, window: window, view: view))
        }

        let keyWindow = displays[index(containing: cursor) ?? 0].window
        keyWindow.makeKeyAndOrderFront(nil)
        keyWindow.makeFirstResponder(displays.first { $0.window === keyWindow }?.view)

        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown, .keyUp, .flagsChanged,
        ]) { [weak self] event in
            let selectingText = MainActor.assumeIsolated { self?.textEvent(event) }
            if let selectingText { return selectingText ? event : nil }
            MainActor.assumeIsolated { self?.handle(event) }
            // Moves go on to AppKit, which keeps the crosshair pointer in place.
            return event.type == .mouseMoved ? event : nil
        }
        // A button that's already down isn't a drag in the overlay.
        buttonDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        pressesSeen = Self.pressCount
        if CGEventSource.keyState(.combinedSessionState, key: 53) { escTicks = -1 }     // Esc already down
        let timer = Timer(timeInterval: 1.0 / 100, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer

        // Becoming active can take a moment (or be refused until you click).
        let nc = NotificationCenter.default
        activeObservers = [
            nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.activeChanged() }
            },
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.activeChanged() }
            },
        ]
        activeChanged()
        displays.forEach { $0.view.playIntro() }
        if let openWindows { findSuggestions(windows: openWindows.windows, missionControl: openWindows.missionControl) }
        // macOS can refuse the first request; ask again now that the overlay is showing.
        MainLoop.run(after: 0.05) { [weak self] in self?.askToBeActive() }
    }

    /// Looks for things to suggest while you can already select; they show up when found.
    private func findSuggestions(windows: [SnapSuggestions.WindowArea], missionControl: Bool) {
        let screens = displays.map { d in
            (image: d.image, scale: d.scale, frame: d.frame,
             usable: NSScreen.screens.first { $0.frame == d.frame }?.visibleFrame ?? d.frame)
        }
        // Our own windows are tucked away by now, so they would look empty.
        let ours = Set(tucked.map { CGWindowID($0.window.windowNumber) })
        let probe = windows.filter { !ours.contains($0.id) }.map { (id: $0.id, size: $0.frame.size) }
        Task.detached(priority: .userInitiated) { [weak self] in
            let parts = await WindowShot.visibleParts(of: probe)
            let shown = SnapSuggestions.visible(windows, parts: parts, trim: !missionControl)
            for (i, d) in screens.enumerated() {
                let found = missionControl
                    ? SnapSuggestions.missionControlWindows(shown, on: d.frame)
                    : SnapSuggestions.find(in: d.image, scale: d.scale, display: d.frame, usable: d.usable,
                                           windows: shown).map { SnapSuggestions.Area(frame: $0) }
                MainLoop.run {
                    guard let self, !self.finished else { return }
                    self.suggestions[i] = found
                    self.render()
                }
            }
        }
    }

    private func finish(with image: CGImage?, scale: CGFloat, action: CaptureAction,
                        screen: NSScreen? = nil, area: NSRect = .zero) {
        guard !finished else { return }
        finished = true
        pendingExit?.cancel()
        pendingExit = nil
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
        pollTimer?.invalidate()
        pollTimer = nil
        activeObservers.forEach { NotificationCenter.default.removeObserver($0) }
        activeObservers = []
        if NSApp.isActive { NSCursor.arrow.set() }
        displays.forEach { $0.window.orderOut(nil) }
        displays.removeAll()
        let searching = image != nil && action == .search
        returnFocus(openingResults: searching)
        // Free whatever was warmed up but won't be used.
        if !(searching && searchProvider == .googleLens) { LensBrowser.discardPrewarmed() }
        if !(searching && searchProvider == .siri) { LookUpPanel.discardPrewarmed() }
        switch action {
        case .screenshot: if let image { Output.deliver(image, scale: scale) }
        case .search: if let image { VisualSearch.run(image, scale: scale) }
        case .record: if let screen { ScreenRecorder.shared.start(screen: screen, rect: area) }
        }
        onFinish?()
    }

    // MARK: Pointer handling

    /// The pointer you see is always the real one, shown as macOS's crosshair; macscr never
    /// draws a second one. macOS lets only the active app change the pointer's shape, so
    /// until macscr is active it stays the normal arrow.
    private func activeChanged() {
        guard !finished else { return }
        if NSApp.isActive, !selectingText { NSCursor.crosshair.set() }
        render()
    }

    /// Where the pointer was for this event, in global coordinates.
    private func location(of event: NSEvent) -> NSPoint {
        event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    // MARK: Activation

    /// The app you were in, given focus back when the overlay closes.
    private var previousApp: NSRunningApplication?
    /// A window of macscr (like Settings) tucked away so activating doesn't raise it, and
    /// the window that was right above it, so it goes back to exactly the same place.
    private struct Tucked {
        let window: NSWindow
        let above: Int?          // window number of whatever was directly in front of it
        let wasKey: Bool
        let depth: Int           // position front-to-back
    }
    private var tucked: [Tucked] = []

    private func askToBeActive() {
        guard !finished, !NSApp.isActive else { return }
        NSApp.activate(ignoringOtherApps: true)
    }

    private func activateForCapture() {
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = front
        }
        // Front-to-back list of ordinary on-screen windows of every app.
        let order: [Int] = ((CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                        kCGNullWindowID) as? [[String: Any]]) ?? [])
            .filter { ($0[kCGWindowLayer as String] as? Int) == 0 }
            .compactMap { $0[kCGWindowNumber as String] as? Int }
        let ours = NSApp.windows.filter { $0.isVisible && !($0 is OverlayWindow) && $0.level == .normal }
        tucked = ours.map { w in
            let above = order.firstIndex(of: w.windowNumber).flatMap { $0 > 0 ? order[$0 - 1] : nil }
            return Tucked(window: w, above: above, wasKey: w.isKeyWindow,
                          depth: order.firstIndex(of: w.windowNumber) ?? Int.max)
        }
        ours.forEach { $0.orderOut(nil) }
        NSApp.activate()
    }

    private func returnFocus(openingResults: Bool) {
        let tucked = self.tucked
        self.tucked = []
        let app = previousApp
        previousApp = nil
        if openingResults {
            // The results window keeps macscr active; focus goes back when it closes.
            if let app { FocusReturn.remember(app) }
        } else if let app, !app.isTerminated {
            NSApp.yieldActivation(to: app)
            app.activate(options: [])
        }
        // An alert that was open gets its keys back.
        NSApp.modalWindow?.makeKeyAndOrderFront(nil)
        guard !tucked.isEmpty else { return }
        // Put Settings etc. back in their old place once the other app has come forward.
        MainLoop.run(after: app == nil ? 0 : 0.25) {
            // Front to back, so a window that was behind another of ours goes back below it.
            for t in tucked.sorted(by: { $0.depth < $1.depth }) {
                let onScreen = ((CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
                                 as? [[String: Any]]) ?? []).compactMap { $0[kCGWindowNumber as String] as? Int }
                if let above = t.above, onScreen.contains(above) {
                    t.window.order(.below, relativeTo: above)
                } else {
                    t.window.orderFrontRegardless()      // it was the front-most window
                }
            }
            if app == nil || openingResults {
                tucked.first(where: { $0.wasKey })?.window.makeKey()
            }
        }
    }

    private func index(containing p: NSPoint) -> Int? {
        displays.firstIndex { d in
            p.x >= d.frame.minX && p.x < d.frame.maxX && p.y >= d.frame.minY && p.y < d.frame.maxY
        }
    }

    private func currentIndex(for p: NSPoint) -> Int {
        if let i = index(containing: p) { return i }
        func distance(_ f: NSRect) -> CGFloat {
            let dx = max(f.minX - p.x, 0, p.x - f.maxX)
            let dy = max(f.minY - p.y, 0, p.y - f.maxY)
            return dx * dx + dy * dy
        }
        return displays.indices.min { distance(displays[$0].frame) < distance(displays[$1].frame) } ?? 0
    }

    private func clamp(_ p: NSPoint, to f: NSRect) -> NSPoint {
        NSPoint(x: min(max(p.x, f.minX), f.maxX), y: min(max(p.y, f.minY), f.maxY))
    }

    private static func rect(_ a: NSPoint, _ b: NSPoint) -> NSRect {
        NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    // MARK: Events

    private func handle(_ event: NSEvent) {
        guard !finished else { return }
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            lastMoveEvent = ProcessInfo.processInfo.systemUptime
            move(to: location(of: event))
        case .leftMouseDown:
            guard event.timestamp > ignoreClicksBefore else { break }        // `poll` had it already
            lastPressWasPolled = false
            press(at: location(of: event), clicks: event.clickCount, flags: event.modifierFlags)
        case .leftMouseUp:
            letGo(flags: event.modifierFlags)
        case .rightMouseDown:
            finish(with: nil, scale: 1, action: .screenshot)       // right-click cancels
        case .keyDown:
            keyDown(event)
        case .keyUp:
            if let code = recordKey.keyCode, UInt32(event.keyCode) == code {
                recordKeyDown = false
                render()
            }
        case .flagsChanged:
            flagsChanged(to: event.modifierFlags)
        default:
            break
        }
    }

    /// What letting go now would do: ⌘ searches, the record key records.
    private func action(for flags: NSEvent.ModifierFlags) -> CaptureAction {
        if flags.contains(.command) { return .search }
        if recordKey.keyCode == nil ? flags.contains(recordKey.flags) : recordKeyDown { return .record }
        return .screenshot
    }

    // MARK: Selecting text

    /// Pressing ⌥ by itself switches between the box and selecting text. (Not when it's
    /// still down from the capture shortcut, or when it's the record key.)
    private func flagsChanged(to flags: NSEvent.ModifierFlags) {
        let before = currentFlags.intersection(Shortcut.relevantModifiers)
        currentFlags = flags
        if before.isEmpty, flags.intersection(Shortcut.relevantModifiers) == .option, recordKey != .option {
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastTextSwitch > 0.25 {
                lastTextSwitch = now
                setSelectingText(!selectingText)
            }
        }
        render()
    }

    private func setSelectingText(_ on: Bool) {
        guard !finished, on != selectingText else { return }
        selectingText = on
        pendingExit?.cancel()
        pendingExit = nil
        drag = .none
        selection = nil
        selectedWindow = nil
        armed = .screenshot
        buttonDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        missedTicks = 0
        if on {
            if textPicker == nil {
                textPicker = TextPicker(screens: displays.compactMap { d in d.window.contentView.map { (d.image, $0) } })
                textPicker?.onStateChange = { [weak self] in self?.render() }
            }
            NSCursor.arrow.set()
            textPicker?.show(in: displays[currentIndex(for: cursor)].window)
        } else {
            textPicker?.hide()
            if NSApp.isActive { NSCursor.crosshair.set() }
        }
        for d in displays {
            // Low enough for the right-click menu to open in front.
            d.window.level = on ? NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1) : .screenSaver
            d.view.showsCrosshair = !on
            if !on, d.window.isKeyWindow { d.window.makeFirstResponder(d.view) }
        }
    }

    /// While selecting text: true lets the event through to the text selection view, false
    /// means it's handled. Nil when not selecting text.
    private func textEvent(_ event: NSEvent) -> Bool? {
        guard selectingText, !finished else { return nil }
        switch event.type {
        case .flagsChanged:
            flagsChanged(to: event.modifierFlags)
            return true
        case .keyDown:
            let mods = event.modifierFlags.intersection(Shortcut.relevantModifiers)
            if (event.keyCode == 53 && mods.isEmpty) || captureShortcut.matches(event) {
                finish(with: nil, scale: 1, action: .screenshot)
                return false
            }
            if mods == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
                if key == "c" {
                    if textPicker?.copySelection() != true { NSSound.beep() }     // `poll` closes the overlay
                    return false
                }
                if key == "a" {
                    NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil)
                    return false
                }
            }
            return true
        case .leftMouseDown, .rightMouseDown:
            cursor = location(of: event)
            askToBeActive()
            return true
        default:
            return true
        }
    }

    private func finishCopying(_ text: String) {
        let frame = displays[currentIndex(for: cursor)].frame
        finish(with: nil, scale: 1, action: .screenshot)
        if let screen = NSScreen.screens.first(where: { $0.frame == frame }) { TextPicker.confirm(text, on: screen) }
    }

    // MARK: Direct input

    /// Reads the button, pointer and held keys straight from the hardware state, many times a
    /// second, and fills in whatever the events missed. macOS can keep events from the overlay:
    /// it swallows the click that makes macscr active, for example, and sends key changes to
    /// another app until then. In Mission Control hardly any of them get here.
    private func poll() {
        guard !finished else { return }
        let state = CGEventSourceStateID.combinedSessionState
        let flags = NSEvent.ModifierFlags(rawValue: UInt(CGEventSource.flagsState(state).rawValue))
        let relevant = Shortcut.relevantModifiers
        let keyDown = recordKey.keyCode.map { CGEventSource.keyState(state, key: CGKeyCode($0)) } ?? false
        if flags.intersection(relevant) != currentFlags.intersection(relevant) || keyDown != recordKeyDown {
            recordKeyDown = keyDown
            flagsChanged(to: flags)
        }
        if selectingText {
            // The button belongs to the text selection view now. Copied (also from its menu)? Done.
            if let text = textPicker?.copiedText { finishCopying(text) }
            pressesSeen = Self.pressCount
            return
        }

        // Esc that went to something else.
        if !CGEventSource.keyState(state, key: 53) {
            escTicks = 0
        } else if escTicks >= 0 {
            escTicks += 1
            if escTicks >= 4, flags.intersection(relevant).isEmpty {
                finish(with: nil, scale: 1, action: .screenshot)
                return
            }
        }

        let down = CGEventSource.buttonState(state, button: .left)
        let pointer = NSEvent.mouseLocation
        // Give the real event a moment to arrive first.
        missedTicks = down == buttonDown ? 0 : missedTicks + 1
        // `poll` only presses for clicks that never arrive as events. Some apps (window or
        // trackpad tools) pass clicks on a second time, so macOS counts more presses than
        // arrive: that must not turn one click into a double-click (the whole screen).
        let now = ProcessInfo.processInfo.systemUptime
        if !down { sawButtonUp = true }
        let quiet = now - lastRelease > 1 && pendingExit == nil
        // A click so short that the button was never seen down.
        let unseen = Self.pressCount &- pressesSeen
        unseenTicks = unseen > 0 && !down && !buttonDown ? unseenTicks + 1 : 0
        if unseenTicks >= 5 {
            if quiet {
                ignoreClicksBefore = now
                press(at: pointer, clicks: 1, flags: flags)
                letGo(flags: flags)
            }
            pressesSeen = Self.pressCount
            unseenTicks = 0
        } else if missedTicks >= 3 {
            if !down {
                letGo(flags: flags)
            } else if sawButtonUp {
                // Only two presses that both never arrived make a double-click here.
                let again = lastPressWasPolled && now - lastPress < NSEvent.doubleClickInterval
                ignoreClicksBefore = now
                press(at: pointer, clicks: again ? 2 : 1, flags: flags)
                lastPressWasPolled = true
            }
        } else if down == buttonDown,
                  ProcessInfo.processInfo.systemUptime - lastMoveEvent > 0.04, hypot(pointer.x - cursor.x, pointer.y - cursor.y) >= 1 {
            move(to: pointer)
        }
    }

    private static var pressCount: UInt32 {
        CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)
    }

    private func press(at p: NSPoint, clicks: Int, flags: NSEvent.ModifierFlags) {
        guard !capturingWindow else { pressesSeen = Self.pressCount; return }
        guard !buttonDown else { return }           // already handled by `poll`
        pressesSeen = Self.pressCount
        buttonDown = true
        missedTicks = 0
        lastPress = ProcessInfo.processInfo.systemUptime
        mouseDown(at: p, clicks: clicks, flags: flags)
    }

    private func letGo(flags: NSEvent.ModifierFlags) {
        guard buttonDown else { return }
        buttonDown = false
        missedTicks = 0
        lastRelease = ProcessInfo.processInfo.systemUptime
        sawButtonUp = false
        pressesSeen = Self.pressCount
        mouseUp(flags: flags)
    }

    private func move(to point: NSPoint) {
        if NSApp.isActive { NSCursor.crosshair.set() }
        var p = point

        switch drag {
        case .creatingRect(let anchor):
            guard let sel = selection else { break }
            let f = displays[sel.index].frame
            p = clamp(p, to: f)
            // The pointer stops just short of the right and bottom edges: include them.
            if p.x > f.maxX - 1.5 { p.x = f.maxX }
            if p.y < f.minY + 1.5 { p.y = f.minY }
            selection = (sel.index, .rect(Self.rect(anchor, p)))
        case .creatingLasso:
            guard let sel = selection, case .lasso(var pts) = sel.shape else { break }
            p = clamp(p, to: displays[sel.index].frame)
            if let last = pts.last, hypot(last.x - p.x, last.y - p.y) >= 1.5 {
                pts.append(p)
                selection = (sel.index, .lasso(pts))
            }
        case .moving(let original, let start):
            guard let sel = selection else { break }
            let f = displays[sel.index].frame
            p = clamp(p, to: f)
            let b = original.bounds
            let dx = min(max(p.x - start.x, f.minX - b.minX), f.maxX - b.maxX)
            let dy = min(max(p.y - start.y, f.minY - b.minY), f.maxY - b.maxY)
            selection = (sel.index, original.offsetBy(dx: dx, dy: dy))
            if dx != 0 || dy != 0 { selectedWindow = nil }
        case .none:
            if index(containing: p) == nil {
                p = clamp(p, to: displays[currentIndex(for: cursor)].frame)
            }
        }
        cursor = p
        render()
    }

    private func mouseDown(at point: NSPoint, clicks: Int, flags: NSEvent.ModifierFlags) {
        cursor = point
        askToBeActive()         // a click on the overlay is a good reason to allow it
        // A second click arrived: this isn't a "tap to close".
        pendingExit?.cancel()
        pendingExit = nil

        let idx = currentIndex(for: cursor)
        let isDoubleClick = clicks >= 2
            && (lastClickPoint.map { hypot($0.x - cursor.x, $0.y - cursor.y) < 6 } ?? false)
        lastClickPoint = cursor

        if isDoubleClick {
            // Double-click: the whole display.
            drag = .none
            selection = (idx, .rect(displays[idx].frame))
            selectedWindow = nil
            armed = action(for: flags)
            if instaSnap {
                commit()
            } else {
                render()
            }
            return
        }

        armed = .screenshot
        if !instaSnap, let sel = selection, sel.index == idx, sel.shape.contains(cursor) {
            drag = .moving(original: sel.shape, mouseStart: cursor)
        } else {
            selectedWindow = nil
            if freeform {
                selection = (idx, .lasso([cursor]))
                drag = .creatingLasso
            } else {
                selection = (idx, .rect(NSRect(origin: cursor, size: .zero)))
                drag = .creatingRect(anchor: cursor)
            }
        }
        render()
    }

    private func mouseUp(flags: NSEvent.ModifierFlags) {
        let wasCreating = drag.isCreating
        drag = .none
        // Only what's held at the moment you let go counts.
        armed = action(for: flags)

        if wasCreating {
            if let sel = selection, sel.shape.isUsable {
                if instaSnap {
                    commit()
                    return
                }
            } else if let p = lastClickPoint, let sel = selection,
                      let area = SnapSuggestions.suggestion(at: p, in: suggestions[sel.index] ?? []) {
                // A tap on a suggestion takes it, at once: no second click can turn it into something else.
                selection = (sel.index, .rect(area.frame))
                selectedWindow = area.window
                if instaSnap {
                    commit()
                    return
                }
            } else {
                // A tap on empty space closes the overlay. Wait for the double-click
                // window first, since a second click means "whole screen".
                selection = nil
                armed = .screenshot
                pendingExit = MainLoop.run(after: NSEvent.doubleClickInterval) { [weak self] in
                    self?.finish(with: nil, scale: 1, action: .screenshot)
                }
            }
        }
        render()
    }

    private func keyDown(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection(Shortcut.relevantModifiers)
        if (event.keyCode == 53 && mods.isEmpty) || captureShortcut.matches(event) {   // Esc or the capture shortcut
            finish(with: nil, scale: 1, action: .screenshot)
        } else if let code = recordKey.keyCode, UInt32(event.keyCode) == code, instaSnap || code != confirmKey.keyCode {
            if !recordKeyDown {
                recordKeyDown = true
                render()
            }
        } else if !instaSnap, selection != nil {
            // The confirm key alone captures; together with a held key it does that key's action.
            let held = action(for: event.modifierFlags)
            let heldFlags = flags(for: held)
            if held != .screenshot, confirmKey.flags.isDisjoint(with: heldFlags),
               confirmKey.matches(event, ignoring: heldFlags) {
                armed = held
                commit()
            } else if confirmKey.matches(event) {
                armed = .screenshot
                commit()
            }
        }
    }

    private func flags(for action: CaptureAction) -> NSEvent.ModifierFlags {
        switch action {
        case .screenshot: return []
        case .search: return .command
        case .record: return recordKey.flags
        }
    }

    private func commit() {
        guard !finished, !capturingWindow, let sel = selection, sel.shape.isUsable else { return }
        let d = displays[sel.index]
        let local = sel.shape.offsetBy(dx: -d.frame.minX, dy: -d.frame.minY)
        let screen = NSScreen.screens.first(where: { $0.frame == d.frame })
        if armed == .record {
            // Video is always a rectangle; a freeform selection records the box around it.
            guard let screen else { return }
            finish(with: nil, scale: 1, action: .record, screen: screen, area: local.bounds)
            return
        }
        let onScreen = Self.crop(d.image, frameSize: d.frame.size, shape: local)
        guard let window = selectedWindow else {
            finish(with: onScreen, scale: d.scale, action: armed, screen: screen)
            return
        }
        // A window in Mission Control: get the real one instead of the small picture of it.
        capturingWindow = true
        let action = armed
        let canvas = CGSize(width: (displays.map { $0.frame.width * $0.scale }.max() ?? 0) * 1.25,
                            height: (displays.map { $0.frame.height * $0.scale }.max() ?? 0) * 1.25)
        // A window of our own was tucked away; it has to be on screen (behind the overlay) again.
        tucked.first { $0.window.windowNumber == Int(window) }?.window.orderFrontRegardless()
        MainLoop.run(after: 4) { [weak self] in         // macOS doesn't answer: use what's on screen
            self?.finish(with: onScreen, scale: d.scale, action: action, screen: screen)
        }
        // macOS 27 only gives the small picture while Mission Control is open: close it first,
        // as clicking a window there normally does.
        var wait: UInt64 = 0
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
            displays.forEach { $0.window.orderOut(nil) }
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Mission Control.app"),
                                               configuration: NSWorkspace.OpenConfiguration())
            wait = 1_000_000_000
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(nanoseconds: wait)
            let image = await WindowShot.capture(window, canvas: canvas)
            MainLoop.run { self?.finish(with: image ?? onScreen, scale: d.scale, action: action, screen: screen) }
        }
    }

    /// Crops the frozen screen to the selection. Freeform selections become a PNG
    /// with transparency outside the lasso.
    private static func crop(_ image: CGImage, frameSize: NSSize, shape: SelectionShape) -> CGImage? {
        let sx = CGFloat(image.width) / frameSize.width
        let sy = CGFloat(image.height) / frameSize.height

        switch shape {
        case .rect(let r):
            // View coords have origin bottom-left; image pixels have origin top-left.
            let pixelRect = CGRect(x: r.minX * sx, y: (frameSize.height - r.maxY) * sy,
                                   width: r.width * sx, height: r.height * sy).integral
            return image.cropping(to: pixelRect)

        case .lasso(let pts):
            // Work in pixel space with the origin bottom-left (same as a bitmap context).
            let b = shape.bounds
            let box = CGRect(x: b.minX * sx, y: b.minY * sy, width: b.width * sx, height: b.height * sy).integral
            let w = Int(box.width), h = Int(box.height)
            guard w > 0, h > 0 else { return nil }
            let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                    ?? CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            let path = CGMutablePath()
            for (i, p) in pts.enumerated() {
                let q = CGPoint(x: p.x * sx - box.minX, y: p.y * sy - box.minY)
                if i == 0 { path.move(to: q) } else { path.addLine(to: q) }
            }
            path.closeSubpath()
            ctx.addPath(path)
            ctx.clip(using: .evenOdd)
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: -box.minX, y: -box.minY,
                                       width: CGFloat(image.width), height: CGFloat(image.height)))
            return ctx.makeImage()
        }
    }

    // MARK: Rendering

    private func render() {
        let dragging = drag.isActive
        let cursorIndex = (dragging ? selection?.index : nil) ?? currentIndex(for: cursor)
        // Preview: what's held right now.
        let held = selectingText ? .screenshot : action(for: currentFlags)
        let confirm = confirmKey.displayString
        let hasSelection = selection != nil && !dragging

        var hint: String? = nil
        if selectingText {
            switch textPicker?.state {
            case .ready: hint = "Drag over text to select it  ·  ⌘C to copy  ·  ⌥ for screenshots  ·  Esc to close"
            case .noText: hint = "No text found  ·  ⌥ for screenshots  ·  Esc to close"
            case .unavailable: hint = "Text can't be read on this Mac  ·  ⌥ for screenshots  ·  Esc to close"
            default: hint = "Reading text…"
            }
        } else if held != .screenshot {
            let key: String, purpose: String
            switch held {
            case .record: (key, purpose) = (recordKey.label, "record this area")
            default: (key, purpose) = ("⌘", "search with \(searchProvider.displayName)")
            }
            if instaSnap {
                hint = dragging ? "Let go while holding \(key) to \(purpose)"
                                : "Drag, then let go while holding \(key) to \(purpose)  ·  double-click for the whole screen"
            } else {
                hint = hasSelection ? "Press \(key)\(confirm) to \(purpose)"
                                    : "Select an area, then press \(key)\(confirm) to \(purpose)"
            }
        } else if !instaSnap {
            let text = recordKey == .option ? "" : "⌥ to select text  ·  "
            hint = hasSelection
                ? "Press \(confirm) to capture  ·  ⌘\(confirm) to search  ·  \(recordKey.label)\(confirm) to record  ·  \(text)drag inside to move  ·  Esc to cancel"
                : "Drag to select\(suggestions.values.contains { !$0.isEmpty } ? " or click an outlined area" : "")  ·  double-click for full screen  ·  Esc to cancel"
        }

        // What a click would take, shown like a selection.
        let suggesting = !dragging && !selectingText
        let hovered = suggesting && selection == nil
            ? SnapSuggestions.suggestion(at: cursor, in: suggestions[cursorIndex] ?? []) : nil

        let drawingLasso: Bool
        if case .creatingLasso = drag { drawingLasso = true } else { drawingLasso = false }

        for (i, d) in displays.enumerated() {
            let origin = d.frame.origin
            var local: SelectionShape? = nil
            if let sel = selection, sel.index == i {
                local = sel.shape.offsetBy(dx: -origin.x, dy: -origin.y)
            } else if let hovered, i == cursorIndex {
                local = .rect(hovered.frame.offsetBy(dx: -origin.x, dy: -origin.y))
            }
            d.view.showSuggestions(suggesting ? (suggestions[i] ?? []).map { $0.frame.offsetBy(dx: -origin.x, dy: -origin.y) } : [])
            d.view.update(selection: local, drawing: drawingLasso,
                          action: held, dimmed: !selectingText,
                          label: held != .record && (hovered?.window ?? selectedWindow) != nil ? "Whole window, full size" : nil, hint: i == cursorIndex ? hint : nil)
        }
    }

    // MARK: Screen grab

    /// Display list from ScreenCaptureKit, kept between captures (refreshed when
    /// displays change or a capture fails).
    private static var cachedContent: SCShareableContent?
    private static var screenObserver: NSObjectProtocol?

    /// Grabs every display and calls `done` on the main thread. Doesn't need the main queue in
    /// between (see `MainLoop`).
    private static func captureAllScreens(done: @escaping @MainActor (Result<[(NSScreen, CGImage)], Error>) -> Void) {
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil
            ) { _ in
                MainLoop.run { CaptureController.cachedContent = nil }
            }
        }
        let screens = NSScreen.screens
        let targets = screens.map { Target(id: $0.displayID, size: $0.frame.size, scale: $0.backingScaleFactor) }
        let cached = cachedContent
        Task.detached(priority: .userInitiated) {
            do {
                var content: SCShareableContent
                var images: [Int: CGImage]
                do {
                    if let cached { content = cached } else { content = try await freshContent() }
                    images = try await capture(targets, content: content)
                } catch {
                    // The cached list may be stale (display unplugged, etc.): try once with a fresh one.
                    content = try await freshContent()
                    images = try await capture(targets, content: content)
                }
                let used = content, grabbed = images
                MainLoop.run {
                    cachedContent = used
                    done(.success(screens.indices.compactMap { i in grabbed[i].map { (screens[i], $0) } }))
                }
            } catch {
                MainLoop.run { done(.failure(error)) }
            }
        }
    }

    private struct Target: Sendable {
        let id: CGDirectDisplayID?
        let size: CGSize
        let scale: CGFloat
    }

    private nonisolated static func freshContent() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    /// The pictures, by index in `targets`.
    private nonisolated static func capture(_ targets: [Target], content: SCShareableContent) async throws -> [Int: CGImage] {
        var jobs: [(index: Int, filter: SCContentFilter, config: SCStreamConfiguration)] = []
        for (i, target) in targets.enumerated() {
            guard let id = target.id,
                  let display = content.displays.first(where: { $0.displayID == id }) else { continue }
            let config = SCStreamConfiguration()
            config.width = Int(target.size.width * target.scale)
            config.height = Int(target.size.height * target.scale)
            config.showsCursor = false
            config.captureResolution = .best
            jobs.append((i, SCContentFilter(display: display, excludingWindows: []), config))
        }
        guard !jobs.isEmpty else { throw CaptureError.noDisplays }

        // Grab every display at the same time.
        var images: [Int: CGImage] = [:]
        try await withThrowingTaskGroup(of: (Int, CGImage).self) { group in
            for job in jobs {
                let filter = job.filter, config = job.config, index = job.index
                group.addTask {
                    (index, try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config))
                }
            }
            for try await (index, image) in group {
                images[index] = image
            }
        }
        return images
    }

    private enum CaptureError: Error { case noDisplays }

    private func showPermissionAlert() {
        ScreenPermission.showAlert()
    }
}

/// An ordinary window, not a non-activating panel: clicking it must make macscr active,
/// or macOS won't let macscr change the pointer.
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override var worksWhenModal: Bool { true }          // also while an alert of ours is open
}

/// Rounded dark label with white text.
final class PillLayer: CALayer {
    private let text = CATextLayer()
    private let fontSize: CGFloat

    init(fontSize: CGFloat, scale: CGFloat) {
        self.fontSize = fontSize
        super.init()
        backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        cornerRadius = 6
        contentsScale = scale
        text.contentsScale = scale
        text.alignmentMode = .center
        addSublayer(text)
        isHidden = true
    }

    override init(layer: Any) {
        fontSize = (layer as? PillLayer)?.fontSize ?? 12
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Sets the text and returns the pill's size.
    func setText(_ string: String) -> CGSize {
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
        let attr = NSAttributedString(string: string, attributes: [
            .font: font, .foregroundColor: NSColor.white,
        ])
        let size = attr.size()
        let padX = fontSize * 0.7, padY = fontSize * 0.35
        let pill = CGSize(width: ceil(size.width + 2 * padX), height: ceil(size.height + 2 * padY))
        text.string = attr
        text.frame = CGRect(x: padX, y: padY, width: ceil(size.width), height: ceil(size.height))
        bounds = CGRect(origin: .zero, size: pill)
        isHidden = false
        return pill
    }
}

/// Shows the frozen screen, dimmed, with the selection at full brightness
/// (rounded corners, thin white outline) and the system crosshair pointer.
final class OverlayView: NSView {
    private let scale: CGFloat
    private let dimLayer = CAShapeLayer()
    private let suggestionLayer = CAShapeLayer()
    private var shownSuggestions: [NSRect] = []
    private let borderLayer = CAShapeLayer()
    private let sizeLabel: PillLayer
    private let hintLabel: PillLayer

    init(frame: NSRect, image: CGImage, scale: CGFloat) {
        self.scale = scale
        sizeLabel = PillLayer(fontSize: 11, scale: scale)
        hintLabel = PillLayer(fontSize: 13, scale: scale)

        super.init(frame: frame)

        let root = CALayer()
        root.contents = image
        root.contentsGravity = .resize
        root.contentsScale = scale
        // Never animate size/position changes (e.g. when the window first lays out).
        let still: [String: CAAction] = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
                                         "contents": NSNull(), "transform": NSNull()]
        root.actions = still
        root.frame = bounds
        layer = root
        wantsLayer = true

        dimLayer.frame = bounds
        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.45).cgColor
        root.addSublayer(dimLayer)

        suggestionLayer.frame = bounds
        suggestionLayer.fillColor = nil
        suggestionLayer.strokeColor = NSColor.white.withAlphaComponent(0.45).cgColor
        suggestionLayer.lineWidth = 1
        suggestionLayer.contentsScale = scale
        root.addSublayer(suggestionLayer)

        borderLayer.frame = bounds
        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        borderLayer.lineWidth = 1
        borderLayer.lineJoin = .round
        borderLayer.contentsScale = scale
        root.addSublayer(borderLayer)

        root.addSublayer(sizeLabel)
        root.addSublayer(hintLabel)

        for l in [dimLayer, suggestionLayer, borderLayer] as [CALayer] { l.actions = still }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    var showsCrosshair = true { didSet { window?.invalidateCursorRects(for: self) } }
    override func resetCursorRects() {
        if showsCrosshair { addCursorRect(bounds, cursor: .crosshair) }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The screen fades to dark instead of switching at once.
    func playIntro() {
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0
        fadeIn.toValue = 1
        fadeIn.duration = 0.22
        fadeIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
        dimLayer.add(fadeIn, forKey: "intro")
    }

    /// Thin outlines around the areas you can click.
    func showSuggestions(_ areas: [NSRect]) {
        guard areas != shownSuggestions else { return }
        let appearing = shownSuggestions.isEmpty
        shownSuggestions = areas
        let path = CGMutablePath()
        for r in areas { path.addPath(outline(for: .rect(r), closed: true)) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        suggestionLayer.path = path
        CATransaction.commit()
        if appearing {
            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0
            fadeIn.toValue = 1
            fadeIn.duration = 0.2
            suggestionLayer.add(fadeIn, forKey: "appear")
        }
    }

    private func outline(for shape: SelectionShape, closed: Bool) -> CGPath {
        switch shape {
        case .rect(let r):
            let radius = min(8, r.width / 2, r.height / 2)
            return CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        case .lasso:
            return shape.path(closed: closed)
        }
    }

    func update(selection: SelectionShape?, drawing: Bool, action: CaptureAction, dimmed: Bool, label: String?, hint: String?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let dim = CGMutablePath()
        dim.addRect(bounds)
        if let shape = selection, shape.bounds.width > 0 || shape.bounds.height > 0 {
            dim.addPath(outline(for: shape, closed: true))
            borderLayer.path = outline(for: shape, closed: !drawing)
            let color: NSColor
            switch action {
            case .screenshot: color = .white.withAlphaComponent(0.9)
            case .search: color = .systemBlue
            case .record: color = .systemRed
            }
            borderLayer.strokeColor = color.cgColor
            borderLayer.lineWidth = action == .screenshot ? 1 : 2
            borderLayer.isHidden = false

            let b = shape.bounds
            if b.width >= 1 && b.height >= 1 {
                let size = sizeLabel.setText(label ?? "\(Int((b.width * scale).rounded())) × \(Int((b.height * scale).rounded()))")
                var origin = CGPoint(x: b.minX, y: b.minY - size.height - 6)
                if origin.y < 2 { origin.y = b.minY + 6 }
                origin.x = min(max(origin.x, 2), bounds.maxX - size.width - 2)
                sizeLabel.frame = CGRect(origin: origin, size: size)
            } else {
                sizeLabel.isHidden = true
            }
        } else {
            borderLayer.isHidden = true
            sizeLabel.isHidden = true
        }
        dimLayer.path = dim
        dimLayer.isHidden = !dimmed

        if let hint {
            let size = hintLabel.setText(hint)
            hintLabel.frame = CGRect(x: (bounds.width - size.width) / 2,
                                     y: bounds.maxY - size.height - 60,
                                     width: size.width, height: size.height)
        } else {
            hintLabel.isHidden = true
        }

        CATransaction.commit()
        CATransaction.flush()       // show it now, whatever the run loop is busy with
    }
}
