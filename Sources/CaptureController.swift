import Cocoa
import ScreenCaptureKit

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Freezes every screen (by grabbing a still of each one), dims it, and lets
/// the user drag out a rectangle.
@MainActor
final class CaptureController {
    var onFinish: (() -> Void)?
    private var windows: [NSWindow] = []
    private var views: [SelectionView] = []
    private var finished = false

    func start() async {
        let shots: [(NSScreen, CGImage)]
        do {
            shots = try await Self.captureAllScreens()
        } catch {
            showPermissionAlert()
            onFinish?()
            return
        }
        guard !shots.isEmpty else { onFinish?(); return }

        let instaSnap = Settings.instaSnap
        let confirmKey = Settings.confirmKey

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

            let scale = screen.backingScaleFactor
            let view = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size),
                                     image: image, scale: scale,
                                     instaSnap: instaSnap, confirmKey: confirmKey)
            view.onSelect = { [weak self] cropped in self?.finish(with: cropped, scale: scale) }
            view.onCancel = { [weak self] in self?.finish(with: nil, scale: scale) }
            view.onBegin = { [weak self] active in
                // Only one selection at a time across all screens.
                self?.views.filter { $0 !== active }.forEach { $0.clearSelection() }
            }
            window.contentView = view
            window.orderFrontRegardless()
            windows.append(window)
            views.append(view)
        }

        // Focus the screen the mouse is on so keys work right away.
        let mouse = NSEvent.mouseLocation
        let keyWindow = windows.first { $0.frame.contains(mouse) } ?? windows[0]
        keyWindow.makeKeyAndOrderFront(nil)
        keyWindow.makeFirstResponder(keyWindow.contentView)
        NSCursor.crosshair.set()
    }

    private func finish(with image: CGImage?, scale: CGFloat) {
        guard !finished else { return }
        finished = true
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        views.removeAll()
        NSCursor.arrow.set()
        if let image { Output.deliver(image, scale: scale) }
        onFinish?()
    }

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

/// Shows the frozen screen, dimmed, with the selected area at full brightness.
final class SelectionView: NSView {
    var onSelect: ((CGImage) -> Void)?
    var onCancel: (() -> Void)?
    var onBegin: ((SelectionView) -> Void)?

    private enum Drag {
        case none
        case creating(anchor: NSPoint)
        case moving(originalOrigin: NSPoint, mouseStart: NSPoint)
    }

    private let image: CGImage
    private let scale: CGFloat
    private let instaSnap: Bool
    private let confirmKey: Shortcut
    private var selection: NSRect?
    private var drag: Drag = .none

    init(frame: NSRect, image: CGImage, scale: CGFloat, instaSnap: Bool, confirmKey: Shortcut) {
        self.image = image
        self.scale = scale
        self.instaSnap = instaSnap
        self.confirmKey = confirmKey
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    func clearSelection() {
        selection = nil
        drag = .none
        needsDisplay = true
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.draw(image, in: bounds)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.45).cgColor)

        if let rect = selection, rect.width > 0, rect.height > 0 {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(rect)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)

            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1)
            ctx.stroke(rect.insetBy(dx: -0.5, dy: -0.5))
            drawSizeLabel(for: rect)
        } else {
            ctx.fill(bounds)
        }

        if !instaSnap {
            let hint: String
            if selection != nil, case .none = drag {
                hint = "Press \(confirmKey.displayString) to capture  ·  drag inside to move  ·  Esc to cancel"
            } else {
                hint = "Drag to select  ·  Esc to cancel"
            }
            drawHint(hint)
        }
    }

    private func drawPill(_ text: String, at origin: NSPoint, fontSize: CGFloat) -> NSRect {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let str = text as NSString
        let size = str.size(withAttributes: attrs)
        let pad: CGFloat = fontSize * 0.5
        let bg = NSRect(x: origin.x, y: origin.y, width: size.width + 2 * pad, height: size.height + pad)
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 6, yRadius: 6).fill()
        str.draw(at: NSPoint(x: bg.minX + pad, y: bg.minY + pad / 2), withAttributes: attrs)
        return bg
    }

    private func pillSize(_ text: String, fontSize: CGFloat) -> NSSize {
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
        let size = (text as NSString).size(withAttributes: [.font: font])
        let pad: CGFloat = fontSize * 0.5
        return NSSize(width: size.width + 2 * pad, height: size.height + pad)
    }

    private func drawSizeLabel(for rect: NSRect) {
        let text = "\(Int((rect.width * scale).rounded())) × \(Int((rect.height * scale).rounded()))"
        let size = pillSize(text, fontSize: 11)
        var origin = NSPoint(x: rect.minX, y: rect.minY - size.height - 6)
        if origin.y < 2 { origin.y = rect.minY + 4 }
        origin.x = min(max(origin.x, 2), bounds.maxX - size.width - 2)
        _ = drawPill(text, at: origin, fontSize: 11)
    }

    private func drawHint(_ text: String) {
        let size = pillSize(text, fontSize: 13)
        let origin = NSPoint(x: (bounds.width - size.width) / 2, y: bounds.maxY - size.height - 60)
        _ = drawPill(text, at: origin, fontSize: 13)
    }

    // MARK: Mouse

    private func point(for event: NSEvent) -> NSPoint {
        let p = convert(event.locationInWindow, from: nil)
        return NSPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        let p = point(for: event)
        if !instaSnap, let sel = selection, sel.contains(p) {
            drag = .moving(originalOrigin: sel.origin, mouseStart: p)
        } else {
            onBegin?(self)
            drag = .creating(anchor: p)
            selection = NSRect(origin: p, size: .zero)
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = point(for: event)
        switch drag {
        case .creating(let a):
            selection = NSRect(x: min(a.x, p.x), y: min(a.y, p.y),
                               width: abs(a.x - p.x), height: abs(a.y - p.y))
        case .moving(let origin, let start):
            guard var sel = selection else { break }
            sel.origin.x = min(max(origin.x + p.x - start.x, 0), bounds.width - sel.width)
            sel.origin.y = min(max(origin.y + p.y - start.y, 0), bounds.height - sel.height)
            selection = sel
        case .none:
            break
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        let wasCreating: Bool
        if case .creating = drag { wasCreating = true } else { wasCreating = false }
        drag = .none

        if wasCreating {
            guard let sel = selection, sel.width >= 3, sel.height >= 3 else {
                // Just a click: reset and let the user try again.
                clearSelection()
                return
            }
            if instaSnap { commit() }
        }
        needsDisplay = true
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(Shortcut.relevantModifiers)
        if event.keyCode == 53 && mods.isEmpty {           // Esc
            onCancel?()
        } else if !instaSnap, selection != nil, confirmKey.matches(event) {
            commit()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    private func commit() {
        guard let rect = selection, rect.width >= 1, rect.height >= 1 else { return }
        let sx = CGFloat(image.width) / bounds.width
        let sy = CGFloat(image.height) / bounds.height
        // View coords have origin bottom-left; image pixels have origin top-left.
        let pixelRect = CGRect(x: rect.minX * sx,
                               y: (bounds.height - rect.maxY) * sy,
                               width: rect.width * sx,
                               height: rect.height * sy).integral
        if let cropped = image.cropping(to: pixelRect) {
            onSelect?(cropped)
        } else {
            onCancel?()
        }
    }
}
