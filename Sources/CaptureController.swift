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
    private var pendingExit: DispatchWorkItem?
    private var commandHeld = false
    private var searchArmed = false                              // ⌘ was held during this selection
    private var recordArmed = false                              // the record key was held (and not ⌘)
    private var recordKeyDown = false                            // record key is down (if it isn't a modifier)
    private var currentFlags: NSEvent.ModifierFlags = []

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
    private var lastMoveEvent: TimeInterval = 0
    private var activeObservers: [NSObjectProtocol] = []
    private var finished = false
    private var cancelRequested = false

    /// Closes the capture without taking a screenshot (Esc or the capture shortcut).
    func cancel() {
        if displays.isEmpty {
            cancelRequested = true      // still grabbing the screens; stop when that's done
        } else {
            finish(with: nil, scale: 1, search: false)
        }
    }

    // MARK: Start / finish

    func start() async {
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

        let shots: [(NSScreen, CGImage)]
        do {
            shots = try await Self.captureAllScreens()
        } catch {
            LensBrowser.discardPrewarmed()
            LookUpPanel.discardPrewarmed()
            showPermissionAlert()
            onFinish?()
            return
        }
        guard !shots.isEmpty, !cancelRequested else {
            LensBrowser.discardPrewarmed()
            LookUpPanel.discardPrewarmed()
            onFinish?()
            return
        }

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
        commandHeld = currentFlags.contains(.command)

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
            window.contentView = view
            window.orderFrontRegardless()
            displays.append(Display(frame: screen.frame, scale: screen.backingScaleFactor,
                                    image: image, window: window, view: view))
        }

        let keyWindow = displays[index(containing: cursor) ?? 0].window
        keyWindow.makeKeyAndOrderFront(nil)
        keyWindow.makeFirstResponder(keyWindow.contentView)

        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown, .keyUp, .flagsChanged,
        ]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            // Moves go on to AppKit, which keeps the crosshair pointer in place.
            return event.type == .mouseMoved ? event : nil
        }
        // A button that's already down isn't a drag in the overlay.
        buttonDown = CGEventSource.buttonState(.combinedSessionState, button: .left)
        let timer = Timer(timeInterval: 1.0 / 100, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer

        // Becoming active can take a moment (or be refused until you click).
        let nc = NotificationCenter.default
        activeObservers = [
            nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.activeChanged() }
            },
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.activeChanged() }
            },
        ]
        activeChanged()
        displays.forEach { $0.view.playIntro() }
        // macOS can refuse the first request; ask again now that the overlay is showing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated { self?.askToBeActive() }
        }
    }

    private func finish(with image: CGImage?, scale: CGFloat, search: Bool,
                        record: (screen: NSScreen, rect: NSRect)? = nil) {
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
        returnFocus(openingResults: image != nil && search)
        // Free whatever was warmed up but won't be used.
        let searching = image != nil && search
        if !(searching && searchProvider == .googleLens) { LensBrowser.discardPrewarmed() }
        if !(searching && searchProvider == .siri) { LookUpPanel.discardPrewarmed() }
        if let image {
            if search {
                VisualSearch.run(image, scale: scale)
            } else {
                Output.deliver(image, scale: scale)
            }
        }
        if let record { ScreenRecorder.shared.start(screen: record.screen, rect: record.rect) }
        onFinish?()
    }

    // MARK: Pointer handling

    /// The pointer you see is always the real one, shown as macOS's crosshair; macscr never
    /// draws a second one. macOS lets only the active app change the pointer's shape, so
    /// until macscr is active it stays the normal arrow.
    private func activeChanged() {
        guard !finished else { return }
        if NSApp.isActive { NSCursor.crosshair.set() }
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
        guard !tucked.isEmpty else { return }
        // Put Settings etc. back in their old place once the other app has come forward.
        DispatchQueue.main.asyncAfter(deadline: .now() + (app == nil ? 0 : 0.25)) {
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
            press(at: location(of: event), clicks: event.clickCount, flags: event.modifierFlags)
        case .leftMouseUp:
            letGo(flags: event.modifierFlags)
        case .rightMouseDown:
            finish(with: nil, scale: 1, search: false)       // right-click cancels
        case .keyDown:
            keyDown(event)
        case .keyUp:
            if let code = recordKey.keyCode, UInt32(event.keyCode) == code {
                recordKeyDown = false
                render()
            }
        case .flagsChanged:
            currentFlags = event.modifierFlags
            commandHeld = currentFlags.contains(.command)
            render()
        default:
            break
        }
    }

    /// Whether the record key is held. ⌘ (search) wins if both are.
    private func isRecordHeld(_ flags: NSEvent.ModifierFlags) -> Bool {
        guard !flags.contains(.command) else { return false }
        return recordKey.keyCode == nil ? flags.contains(recordKey.flags) : recordKeyDown
    }

    // MARK: Direct input

    /// Reads the button, pointer and held keys straight from the hardware state, many times a
    /// second, and fills in whatever the events missed. macOS can keep events from the overlay:
    /// it swallows the click that makes macscr active, for example, and sends key changes to
    /// another app until then.
    private func poll() {
        guard !finished else { return }
        let state = CGEventSourceStateID.combinedSessionState
        let flags = NSEvent.ModifierFlags(rawValue: UInt(CGEventSource.flagsState(state).rawValue))
        let relevant = Shortcut.relevantModifiers
        let keyDown = recordKey.keyCode.map { CGEventSource.keyState(state, key: CGKeyCode($0)) } ?? false
        if flags.intersection(relevant) != currentFlags.intersection(relevant) || keyDown != recordKeyDown {
            currentFlags = flags
            commandHeld = flags.contains(.command)
            recordKeyDown = keyDown
            render()
        }

        let down = CGEventSource.buttonState(state, button: .left)
        let pointer = NSEvent.mouseLocation
        // Give the real event a moment to arrive first.
        missedTicks = down == buttonDown ? 0 : missedTicks + 1
        if missedTicks >= 3 {
            if down {
                let again = ProcessInfo.processInfo.systemUptime - lastPress < NSEvent.doubleClickInterval
                press(at: pointer, clicks: again ? 2 : 1, flags: flags)
            } else {
                letGo(flags: flags)
            }
        } else if down, buttonDown, drag.isActive,
                  ProcessInfo.processInfo.systemUptime - lastMoveEvent > 0.04, hypot(pointer.x - cursor.x, pointer.y - cursor.y) >= 1 {
            move(to: pointer)
        }
    }

    private func press(at p: NSPoint, clicks: Int, flags: NSEvent.ModifierFlags) {
        guard !buttonDown else { return }           // already handled by `poll`
        buttonDown = true
        missedTicks = 0
        lastPress = ProcessInfo.processInfo.systemUptime
        mouseDown(at: p, clicks: clicks, flags: flags)
    }

    private func letGo(flags: NSEvent.ModifierFlags) {
        guard buttonDown else { return }
        buttonDown = false
        missedTicks = 0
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
        let withCommand = flags.contains(.command)
        let isDoubleClick = clicks >= 2
            && (lastClickPoint.map { hypot($0.x - cursor.x, $0.y - cursor.y) < 6 } ?? false)
        lastClickPoint = cursor

        if isDoubleClick {
            // Double-click: the whole display.
            drag = .none
            selection = (idx, .rect(displays[idx].frame))
            searchArmed = withCommand
            recordArmed = isRecordHeld(flags)
            if instaSnap {
                commit()
            } else {
                render()
            }
            return
        }

        searchArmed = false
        recordArmed = false
        if !instaSnap, let sel = selection, sel.index == idx, sel.shape.contains(cursor) {
            drag = .moving(original: sel.shape, mouseStart: cursor)
        } else {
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
        // Search only if ⌘ is held at the moment you let go.
        searchArmed = flags.contains(.command)
        // Same for the record key: video instead of a screenshot.
        recordArmed = isRecordHeld(flags)

        if wasCreating {
            if let sel = selection, sel.shape.isUsable {
                if instaSnap {
                    commit()
                    return
                }
            } else {
                // A tap on empty space closes the overlay. Wait for the double-click
                // window first, since a second click means "whole screen".
                selection = nil
                searchArmed = false
                recordArmed = false
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated { self?.finish(with: nil, scale: 1, search: false) }
                }
                pendingExit = work
                DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
            }
        }
        render()
    }

    private func keyDown(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection(Shortcut.relevantModifiers)
        if (event.keyCode == 53 && mods.isEmpty) || captureShortcut.matches(event) {   // Esc or the capture shortcut
            finish(with: nil, scale: 1, search: false)
        } else if let code = recordKey.keyCode, UInt32(event.keyCode) == code, instaSnap || code != confirmKey.keyCode {
            if !recordKeyDown {
                recordKeyDown = true
                render()
            }
        } else if !instaSnap, selection != nil {
            if isRecordHeld(event.modifierFlags), confirmKey.flags.isDisjoint(with: recordKey.flags),
               confirmKey.matches(event, ignoring: recordKey.flags) {
                searchArmed = false
                recordArmed = true          // record key + confirm key records
                commit()
            } else if confirmKey.matches(event) {
                searchArmed = false
                recordArmed = false
                commit()
            } else if mods.contains(.command), confirmKey.matches(event, ignoring: .command) {
                searchArmed = true          // ⌘ + confirm key searches
                recordArmed = false
                commit()
            }
        }
    }

    private func commit() {
        guard let sel = selection, sel.shape.isUsable else { return }
        let d = displays[sel.index]
        let local = sel.shape.offsetBy(dx: -d.frame.minX, dy: -d.frame.minY)
        if recordArmed {
            // Video is always a rectangle; a freeform selection records the box around it.
            guard let screen = NSScreen.screens.first(where: { $0.frame == d.frame }) else { return }
            finish(with: nil, scale: 1, search: false, record: (screen, local.bounds))
            return
        }
        let search = searchArmed
        finish(with: Self.crop(d.image, frameSize: d.frame.size, shape: local), scale: d.scale, search: search)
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
        let searching = selection != nil && commandHeld      // preview: ⌘ is down right now
        let recording = isRecordHeld(currentFlags)           // same for the record key
        let name = searchProvider.displayName

        var hint: String? = nil
        if commandHeld {
            if instaSnap {
                hint = dragging ? "Let go while holding ⌘ to search with \(name)"
                                : "Drag, then let go while holding ⌘ to search with \(name)"
            } else {
                hint = selection != nil && !dragging
                    ? "Press ⌘\(confirmKey.displayString) to search with \(name)"
                    : "Select an area, then press ⌘\(confirmKey.displayString) to search with \(name)"
            }
        } else if recording {
            let key = recordKey.label
            if instaSnap {
                hint = dragging ? "Let go while holding \(key) to record this area"
                                : "Holding \(key): drag to record an area  ·  double-click to record the whole screen"
            } else {
                hint = selection != nil && !dragging
                    ? "Press \(key)\(confirmKey.displayString) to record this area"
                    : "Select an area, then press \(key)\(confirmKey.displayString) to record it"
            }
        } else if !instaSnap {
            hint = (selection != nil && !dragging)
                ? "Press \(confirmKey.displayString) to capture  ·  ⌘\(confirmKey.displayString) to search  ·  \(recordKey.label)\(confirmKey.displayString) to record  ·  drag inside to move  ·  Esc to cancel"
                : "Drag to select  ·  double-click for full screen  ·  Esc to cancel"
        }

        let drawingLasso: Bool
        if case .creatingLasso = drag { drawingLasso = true } else { drawingLasso = false }

        for (i, d) in displays.enumerated() {
            let origin = d.frame.origin
            var local: SelectionShape? = nil
            if let sel = selection, sel.index == i {
                local = sel.shape.offsetBy(dx: -origin.x, dy: -origin.y)
            }
            d.view.update(selection: local, drawing: drawingLasso,
                          searching: searching, recording: recording, hint: i == cursorIndex ? hint : nil)
        }
    }

    // MARK: Screen grab

    /// Display list from ScreenCaptureKit, kept between captures (refreshed when
    /// displays change or a capture fails).
    private static var cachedContent: SCShareableContent?
    private static var screenObserver: NSObjectProtocol?

    private static func shareableContent(refresh: Bool) async throws -> SCShareableContent {
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { CaptureController.cachedContent = nil }
            }
        }
        if !refresh, let cached = cachedContent { return cached }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cachedContent = content
        return content
    }

    private static func captureAllScreens() async throws -> [(NSScreen, CGImage)] {
        do {
            return try await captureAllScreens(content: try await shareableContent(refresh: false))
        } catch {
            // The cached list may be stale (display unplugged, etc.): try once with a fresh one.
            return try await captureAllScreens(content: try await shareableContent(refresh: true))
        }
    }

    private static func captureAllScreens(content: SCShareableContent) async throws -> [(NSScreen, CGImage)] {
        let screens = NSScreen.screens
        var jobs: [(index: Int, filter: SCContentFilter, config: SCStreamConfiguration)] = []
        for (i, screen) in screens.enumerated() {
            guard let id = screen.displayID,
                  let display = content.displays.first(where: { $0.displayID == id }) else { continue }
            let config = SCStreamConfiguration()
            config.width = Int(screen.frame.width * screen.backingScaleFactor)
            config.height = Int(screen.frame.height * screen.backingScaleFactor)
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
        return jobs.compactMap { job in images[job.index].map { (screens[job.index], $0) } }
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

        borderLayer.frame = bounds
        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.9).cgColor
        borderLayer.lineWidth = 1
        borderLayer.lineJoin = .round
        borderLayer.contentsScale = scale
        root.addSublayer(borderLayer)

        root.addSublayer(sizeLabel)
        root.addSublayer(hintLabel)

        for l in [dimLayer, borderLayer] as [CALayer] { l.actions = still }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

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

    private func outline(for shape: SelectionShape, closed: Bool) -> CGPath {
        switch shape {
        case .rect(let r):
            let radius = min(8, r.width / 2, r.height / 2)
            return CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        case .lasso:
            return shape.path(closed: closed)
        }
    }

    func update(selection: SelectionShape?, drawing: Bool, searching: Bool,
                recording: Bool, hint: String?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let dim = CGMutablePath()
        dim.addRect(bounds)
        if let shape = selection, shape.bounds.width > 0 || shape.bounds.height > 0 {
            dim.addPath(outline(for: shape, closed: true))
            borderLayer.path = outline(for: shape, closed: !drawing)
            borderLayer.strokeColor = searching ? NSColor.systemBlue.cgColor
                                                : recording ? NSColor.systemRed.cgColor
                                                : NSColor.white.withAlphaComponent(0.9).cgColor
            borderLayer.lineWidth = searching || recording ? 2 : 1
            borderLayer.isHidden = false

            let b = shape.bounds
            if b.width >= 1 && b.height >= 1 {
                let size = sizeLabel.setText("\(Int((b.width * scale).rounded())) × \(Int((b.height * scale).rounded()))")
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
