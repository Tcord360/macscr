import Cocoa
import QuartzCore
import ScreenCaptureKit

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Freezes every screen (by grabbing a still of each one), dims it, and lets
/// the user drag out a rectangle.
///
/// Hot corners: while capturing, the real pointer is detached from the mouse
/// and hidden, so it stays where it was and can never reach a screen corner.
/// macscr draws its own crosshair and moves it from the mouse/trackpad deltas.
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
        case creating(anchor: NSPoint)
        case moving(originalOrigin: NSPoint, mouseStart: NSPoint)
    }

    private var displays: [Display] = []
    private var cursor: NSPoint = .zero                      // virtual pointer, global coords
    private var selection: (index: Int, rect: NSRect)?       // global coords
    private var drag: Drag = .none
    private var lastClickPoint: NSPoint?
    private var instaSnap = true
    private var confirmKey = Shortcut.defaultConfirm
    private var monitor: Any?
    private var cursorDetached = false
    private var finished = false
    private var cancelRequested = false
    private var captureShortcut = Shortcut.defaultCapture

    // MARK: Start / finish

    /// Closes the capture without taking a screenshot (Esc or the capture shortcut).
    func cancel() {
        if displays.isEmpty {
            cancelRequested = true      // still grabbing the screens; stop when that's done
        } else {
            finish(with: nil, scale: 1)
        }
    }

    func start() async {
        let shots: [(NSScreen, CGImage)]
        do {
            shots = try await Self.captureAllScreens()
        } catch {
            showPermissionAlert()
            onFinish?()
            return
        }
        guard !shots.isEmpty, !cancelRequested else { onFinish?(); return }

        instaSnap = Settings.instaSnap
        confirmKey = Settings.confirmKey
        captureShortcut = Settings.shortcut
        cursor = NSEvent.mouseLocation

        NSApp.activate()
        for (screen, image) in shots {
            let window = OverlayWindow(contentRect: screen.frame, styleMask: .borderless,
                                       backing: .buffered, defer: false)
            window.setFrame(screen.frame, display: false)
            window.isReleasedWhenClosed = false
            window.level = .screenSaver           // above the menu bar and Dock
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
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

        // Events go to the window under the real pointer, which won't move from now on.
        let keyWindow = displays[index(containing: cursor) ?? 0].window
        keyWindow.makeKeyAndOrderFront(nil)
        keyWindow.makeFirstResponder(keyWindow.contentView)

        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown,
        ]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return nil
        }

        detachCursor()
        render()
    }

    private func finish(with image: CGImage?, scale: CGFloat) {
        guard !finished else { return }
        finished = true
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
        reattachCursor()
        displays.forEach { $0.window.orderOut(nil) }
        displays.removeAll()
        if let image { Output.deliver(image, scale: scale) }
        onFinish?()
    }

    // MARK: Pointer handling

    private func detachCursor() {
        NSCursor.hide()
        CGAssociateMouseAndMouseCursorPosition(0)
        cursorDetached = true
    }

    private func reattachCursor() {
        guard cursorDetached else { return }
        cursorDetached = false
        CGAssociateMouseAndMouseCursorPosition(1)
        // Put the real pointer where the crosshair ended up (but never exactly in a corner).
        let p = awayFromCorners(cursor)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        CGWarpMouseCursorPosition(CGPoint(x: p.x, y: primaryHeight - p.y))
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
    }

    private func awayFromCorners(_ p: NSPoint) -> NSPoint {
        guard !displays.isEmpty else { return p }
        let f = displays[currentIndex(for: p)].frame
        let margin: CGFloat = 4
        var q = p
        let nearX = p.x < f.minX + margin || p.x > f.maxX - margin
        let nearY = p.y < f.minY + margin || p.y > f.maxY - margin
        if nearX && nearY {
            q.x = min(max(p.x, f.minX + margin), f.maxX - margin)
            q.y = min(max(p.y, f.minY + margin), f.maxY - margin)
        }
        return q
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
            move(by: event)
        case .leftMouseDown:
            mouseDown(event)
        case .leftMouseUp:
            mouseUp()
        case .rightMouseDown:
            finish(with: nil, scale: 1)          // right-click cancels
        case .keyDown:
            keyDown(event)
        default:
            break
        }
    }

    private func move(by event: NSEvent) {
        // deltaY is positive when moving down; Cocoa's y axis points up.
        var p = NSPoint(x: cursor.x + event.deltaX, y: cursor.y - event.deltaY)

        switch drag {
        case .creating(let anchor):
            guard let sel = selection else { break }
            p = clamp(p, to: displays[sel.index].frame)
            selection = (sel.index, Self.rect(anchor, p))
        case .moving(let origin, let start):
            guard var sel = selection else { break }
            let f = displays[sel.index].frame
            p = clamp(p, to: f)
            sel.rect.origin.x = min(max(origin.x + p.x - start.x, f.minX), f.maxX - sel.rect.width)
            sel.rect.origin.y = min(max(origin.y + p.y - start.y, f.minY), f.maxY - sel.rect.height)
            selection = sel
        case .none:
            if index(containing: p) == nil {
                p = clamp(p, to: displays[currentIndex(for: cursor)].frame)
            }
        }
        cursor = p
        render()
    }

    private func mouseDown(_ event: NSEvent) {
        let idx = currentIndex(for: cursor)
        let isDoubleClick = event.clickCount >= 2
            && (lastClickPoint.map { hypot($0.x - cursor.x, $0.y - cursor.y) < 6 } ?? false)
        lastClickPoint = cursor

        if isDoubleClick {
            // Double-click: the whole display.
            drag = .none
            selection = (idx, displays[idx].frame)
            if instaSnap {
                commit()
            } else {
                render()
            }
            return
        }

        if !instaSnap, let sel = selection, sel.rect.insetBy(dx: -1, dy: -1).contains(cursor) {
            drag = .moving(originalOrigin: sel.rect.origin, mouseStart: cursor)
        } else {
            selection = (idx, NSRect(origin: cursor, size: .zero))
            drag = .creating(anchor: cursor)
        }
        render()
    }

    private func mouseUp() {
        if case .creating = drag {
            drag = .none
            if let sel = selection, sel.rect.width >= 3, sel.rect.height >= 3 {
                if instaSnap {
                    commit()
                    return
                }
            } else {
                selection = nil      // just a click: start over
            }
        } else {
            drag = .none
        }
        render()
    }

    private func keyDown(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection(Shortcut.relevantModifiers)
        if (event.keyCode == 53 && mods.isEmpty) || captureShortcut.matches(event) {   // Esc or the capture shortcut
            finish(with: nil, scale: 1)
        } else if !instaSnap, selection != nil, confirmKey.matches(event) {
            commit()
        }
    }

    private func commit() {
        guard let sel = selection, sel.rect.width >= 1, sel.rect.height >= 1 else { return }
        let d = displays[sel.index]
        let local = sel.rect.offsetBy(dx: -d.frame.minX, dy: -d.frame.minY)
        let sx = CGFloat(d.image.width) / d.frame.width
        let sy = CGFloat(d.image.height) / d.frame.height
        // View coords have origin bottom-left; image pixels have origin top-left.
        let pixelRect = CGRect(x: local.minX * sx,
                               y: (d.frame.height - local.maxY) * sy,
                               width: local.width * sx,
                               height: local.height * sy).integral
        finish(with: d.image.cropping(to: pixelRect), scale: d.scale)
    }

    // MARK: Rendering

    private func render() {
        var dragging = false
        if case .none = drag {} else { dragging = true }
        let cursorIndex = (dragging ? selection?.index : nil) ?? currentIndex(for: cursor)

        var hint: String? = nil
        if !instaSnap {
            hint = (selection != nil && !dragging)
                ? "Press \(confirmKey.displayString) to capture  ·  drag inside to move  ·  double-click for full screen  ·  Esc or \(captureShortcut.displayString) to cancel"
                : "Drag to select  ·  double-click for full screen  ·  Esc or \(captureShortcut.displayString) to cancel"
        }

        for (i, d) in displays.enumerated() {
            let origin = d.frame.origin
            let localCursor = i == cursorIndex ? NSPoint(x: cursor.x - origin.x, y: cursor.y - origin.y) : nil
            var localSelection: NSRect? = nil
            if let sel = selection, sel.index == i {
                localSelection = sel.rect.offsetBy(dx: -origin.x, dy: -origin.y)
            }
            d.view.update(cursor: localCursor, selection: localSelection,
                          hint: i == cursorIndex ? hint : nil)
        }
    }

    // MARK: Screen grab

    private static func captureAllScreens() async throws -> [(NSScreen, CGImage)] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var result: [(NSScreen, CGImage)] = []
        for screen in NSScreen.screens {
            guard let id = screen.displayID,
                  let display = content.displays.first(where: { $0.displayID == id }) else { continue }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = Int(screen.frame.width * screen.backingScaleFactor)
            config.height = Int(screen.frame.height * screen.backingScaleFactor)
            config.showsCursor = false
            config.captureResolution = .best
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            result.append((screen, image))
        }
        return result
    }

    private func showPermissionAlert() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "macscr needs Screen Recording permission"
        alert.informativeText = "Open System Settings → Privacy & Security → Screen & System Audio Recording, turn on macscr, then quit and reopen macscr."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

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

/// Shows the frozen screen, dimmed, with the selection at full brightness and
/// macscr's own crosshair pointer. Layer-based so it stays smooth.
final class OverlayView: NSView {
    private let scale: CGFloat
    private let dimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let crossShadow = CAShapeLayer()
    private let cross = CAShapeLayer()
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
        layer = root
        wantsLayer = true

        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.45).cgColor

        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.white.cgColor
        borderLayer.lineWidth = 1

        crossShadow.fillColor = nil
        crossShadow.strokeColor = NSColor.black.withAlphaComponent(0.7).cgColor
        crossShadow.lineWidth = 3
        cross.fillColor = nil
        cross.strokeColor = NSColor.white.cgColor
        cross.lineWidth = 1

        for l in [dimLayer, borderLayer, crossShadow, cross] as [CAShapeLayer] {
            l.frame = bounds
            l.contentsScale = scale
            root.addSublayer(l)
        }
        root.addSublayer(sizeLabel)
        root.addSublayer(hintLabel)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(cursor: NSPoint?, selection: NSRect?, hint: String?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let dim = CGMutablePath()
        dim.addRect(bounds)
        if let s = selection, s.width > 0, s.height > 0 {
            dim.addRect(s)
            borderLayer.path = CGPath(rect: s.insetBy(dx: -0.5, dy: -0.5), transform: nil)
            borderLayer.isHidden = false

            let size = sizeLabel.setText("\(Int((s.width * scale).rounded())) × \(Int((s.height * scale).rounded()))")
            var origin = CGPoint(x: s.minX, y: s.minY - size.height - 6)
            if origin.y < 2 { origin.y = s.minY + 6 }
            origin.x = min(max(origin.x, 2), bounds.maxX - size.width - 2)
            sizeLabel.frame = CGRect(origin: origin, size: size)
        } else {
            borderLayer.isHidden = true
            sizeLabel.isHidden = true
        }
        dimLayer.path = dim

        if let c = cursor {
            let r: CGFloat = 11, gap: CGFloat = 3
            let p = CGMutablePath()
            p.move(to: CGPoint(x: c.x - r, y: c.y)); p.addLine(to: CGPoint(x: c.x - gap, y: c.y))
            p.move(to: CGPoint(x: c.x + gap, y: c.y)); p.addLine(to: CGPoint(x: c.x + r, y: c.y))
            p.move(to: CGPoint(x: c.x, y: c.y - r)); p.addLine(to: CGPoint(x: c.x, y: c.y - gap))
            p.move(to: CGPoint(x: c.x, y: c.y + gap)); p.addLine(to: CGPoint(x: c.x, y: c.y + r))
            cross.path = p
            crossShadow.path = p
            cross.isHidden = false
            crossShadow.isHidden = false
        } else {
            cross.isHidden = true
            crossShadow.isHidden = true
        }

        if let hint {
            let size = hintLabel.setText(hint)
            hintLabel.frame = CGRect(x: (bounds.width - size.width) / 2,
                                     y: bounds.maxY - size.height - 60,
                                     width: size.width, height: size.height)
        } else {
            hintLabel.isHidden = true
        }

        CATransaction.commit()
    }
}
