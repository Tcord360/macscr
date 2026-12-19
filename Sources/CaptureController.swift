import Cocoa
import QuartzCore
import CoreImage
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
    private var cursor: NSPoint = .zero                          // virtual pointer, global coords
    private var selection: (index: Int, shape: SelectionShape)?  // global coords
    private var drag: Drag = .none
    private var lastClickPoint: NSPoint?
    private var pendingExit: DispatchWorkItem?
    private var commandHeld = false
    private var searchArmed = false                              // ⌘ was held during this selection

    private var instaSnap = true
    private var effects = true
    private var committing = false
    private var freeform = false
    private var searchProvider = SearchProvider.googleLens
    private var confirmKey = Shortcut.defaultConfirm
    private var captureShortcut = Shortcut.defaultCapture

    private var monitor: Any?
    private var cursorDetached = false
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

        // Start the tiny Lens browser only while the overlay is up (and only if it may be used).
        if Settings.searchProvider == .googleLens {
            LensBrowser.prewarm()
        }

        let shots: [(NSScreen, CGImage)]
        do {
            shots = try await Self.captureAllScreens()
        } catch {
            LensBrowser.discardPrewarmed()
            showPermissionAlert()
            onFinish?()
            return
        }
        guard !shots.isEmpty, !cancelRequested else {
            LensBrowser.discardPrewarmed()
            onFinish?()
            return
        }

        instaSnap = Settings.instaSnap
        effects = Settings.overlayEffects
        freeform = Settings.selectionMode == .freeform
        searchProvider = Settings.searchProvider
        confirmKey = Settings.confirmKey
        captureShortcut = Settings.shortcut
        cursor = NSEvent.mouseLocation
        commandHeld = NSEvent.modifierFlags.contains(.command)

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
                                   image: image, scale: screen.backingScaleFactor, effects: effects)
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
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown, .flagsChanged,
        ]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return nil
        }

        detachCursor()
        render()
        displays.forEach { $0.view.playIntro() }
        if effects { Haptics.ripple() }

        // Frosted copies of each screen for the glass selection (made in the background).
        if effects {
            for d in displays {
                let image = d.image
                weak var view = d.view
                DispatchQueue.global(qos: .userInitiated).async {
                    let blurred = GlassBlur.make(from: image)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { view?.setBlurredImage(blurred) }
                    }
                }
            }
        }
    }

    private func finish(with image: CGImage?, scale: CGFloat, search: Bool) {
        guard !finished else { return }
        finished = true
        pendingExit?.cancel()
        pendingExit = nil
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
        reattachCursor()
        displays.forEach { $0.window.orderOut(nil) }
        displays.removeAll()
        let lensSearch = image != nil && search && searchProvider == .googleLens
        if !lensSearch {
            LensBrowser.discardPrewarmed()      // no Lens window coming: free WebKit right away
        }
        if let image {
            if search {
                VisualSearch.run(image, scale: scale)
            } else {
                Output.deliver(image, scale: scale)
            }
        }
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
        guard !finished, !committing else { return }
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            move(by: event)
        case .leftMouseDown:
            mouseDown(event)
        case .leftMouseUp:
            mouseUp(event)
        case .rightMouseDown:
            finish(with: nil, scale: 1, search: false)       // right-click cancels
        case .keyDown:
            keyDown(event)
        case .flagsChanged:
            commandHeld = event.modifierFlags.contains(.command)
            render()
        default:
            break
        }
    }

    private func move(by event: NSEvent) {
        // deltaY is positive when moving down; Cocoa's y axis points up.
        var p = NSPoint(x: cursor.x + event.deltaX, y: cursor.y - event.deltaY)

        switch drag {
        case .creatingRect(let anchor):
            guard let sel = selection else { break }
            p = clamp(p, to: displays[sel.index].frame)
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

    private func mouseDown(_ event: NSEvent) {
        // A second click arrived: this isn't a "tap to close".
        pendingExit?.cancel()
        pendingExit = nil

        let idx = currentIndex(for: cursor)
        let withCommand = event.modifierFlags.contains(.command)
        let isDoubleClick = event.clickCount >= 2
            && (lastClickPoint.map { hypot($0.x - cursor.x, $0.y - cursor.y) < 6 } ?? false)
        lastClickPoint = cursor

        if isDoubleClick {
            // Double-click: the whole display.
            drag = .none
            selection = (idx, .rect(displays[idx].frame))
            searchArmed = withCommand
            if instaSnap {
                commit()
            } else {
                render()
            }
            return
        }

        searchArmed = false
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

    private func mouseUp(_ event: NSEvent) {
        let wasCreating = drag.isCreating
        drag = .none
        // Search only if ⌘ is held at the moment you let go.
        searchArmed = event.modifierFlags.contains(.command)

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
        } else if !instaSnap, selection != nil {
            if confirmKey.matches(event) {
                searchArmed = false
                commit()
            } else if mods.contains(.command), confirmKey.matches(event, ignoring: .command) {
                searchArmed = true          // ⌘ + confirm key searches
                commit()
            }
        }
    }

    private func commit() {
        guard let sel = selection, sel.shape.isUsable else { return }
        let d = displays[sel.index]
        let local = sel.shape.offsetBy(dx: -d.frame.minX, dy: -d.frame.minY)
        let search = searchArmed
        let cropped = Self.crop(d.image, frameSize: d.frame.size, shape: local)
        guard effects else {
            finish(with: cropped, scale: d.scale, search: search)
            return
        }
        // Let the glass flatten first, then take the shot (the image is already frozen).
        Haptics.tap()
        committing = true
        render()
        d.view.playReveal(duration: 0.3)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            MainActor.assumeIsolated { self?.finish(with: cropped, scale: d.scale, search: search) }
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
        let searching = selection != nil && commandHeld      // preview: ⌘ is down right now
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
        } else if !instaSnap {
            hint = (selection != nil && !dragging)
                ? "Press \(confirmKey.displayString) to capture  ·  ⌘\(confirmKey.displayString) to search  ·  drag inside to move  ·  Esc to cancel"
                : "Drag to select  ·  double-click for full screen  ·  Esc to cancel"
        }

        let drawingLasso: Bool
        if case .creatingLasso = drag { drawingLasso = true } else { drawingLasso = false }

        for (i, d) in displays.enumerated() {
            let origin = d.frame.origin
            let localCursor = i == cursorIndex ? NSPoint(x: cursor.x - origin.x, y: cursor.y - origin.y) : nil
            var local: SelectionShape? = nil
            if let sel = selection, sel.index == i {
                local = sel.shape.offsetBy(dx: -origin.x, dy: -origin.y)
            }
            d.view.update(cursor: committing ? nil : localCursor, selection: local, drawing: drawingLasso,
                          glassActive: dragging || committing, searching: searching,
                          hint: (i == cursorIndex && !committing) ? hint : nil)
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
        ScreenPermission.showAlert()
    }
}

final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Rounded translucent label with white text.
final class PillLayer: CALayer {
    private let text = CATextLayer()
    private let fontSize: CGFloat

    init(fontSize: CGFloat, scale: CGFloat) {
        self.fontSize = fontSize
        super.init()
        backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        borderWidth = 0.5
        cornerRadius = 9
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
        let padX = fontSize * 0.8, padY = fontSize * 0.4
        let pill = CGSize(width: ceil(size.width + 2 * padX), height: ceil(size.height + 2 * padY))
        text.string = attr
        text.frame = CGRect(x: padX, y: padY, width: ceil(size.width), height: ceil(size.height))
        bounds = CGRect(origin: .zero, size: pill)
        isHidden = false
        return pill
    }
}

/// Softly blurred copy of a screen for the background. Made off the main thread.
enum GlassBlur {
    static let context = CIContext(options: [.cacheIntermediates: false])

    static func make(from image: CGImage) -> CGImage? {
        let source = CIImage(cgImage: image)
        let small = source.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        let blurred = small.clampedToExtent()
            .applyingGaussianBlur(sigma: 2.5)
            .cropped(to: small.extent)
        return context.createCGImage(blurred, from: small.extent)
    }
}

/// Liquid-glass lens: the inside stays sharp and undistorted, while a band along
/// the edges squeezes and bends the content toward the border, like light
/// refracting through a thick rounded glass edge. Built from a grid of layers,
/// each showing a stretched slice of the screen (GPU only, no re-rendering).
final class GlassLensLayer: CALayer {
    private let bands = 7
    private var cells: [CALayer] = []
    private var inners: [CALayer] = []
    private var imageSize: CGSize = .zero

    init(image: CGImage, size: CGSize, scale: CGFloat) {
        super.init()
        imageSize = size
        let count = (2 * bands + 1) * (2 * bands + 1)
        for _ in 0..<count {
            let cell = CALayer()
            cell.masksToBounds = true
            let inner = CALayer()
            inner.contents = image
            inner.contentsGravity = .resize
            inner.contentsScale = scale
            cell.addSublayer(inner)
            addSublayer(cell)
            cells.append(cell)
            inners.append(inner)
        }
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private struct Segment { var d0, d1, s0, s1: CGFloat }

    /// Edge band width for a selection.
    static func edgeWidth(for rect: CGRect) -> CGFloat {
        min(30, rect.width * 0.22, rect.height * 0.22)
    }

    /// One axis: destination slices and the source slices shown in them.
    private func axis(_ lo: CGFloat, _ hi: CGFloat, edge e: CGFloat, strength: CGFloat) -> [Segment] {
        let pull = 1.1 * strength
        // Source position for a point d (0 = edge, e = inner end of the band). At the edge,
        // content from just outside the selection is pulled in and squeezed.
        func source(_ d: CGFloat) -> CGFloat { d - pull * e * pow(1 - d / e, 2) }
        // Thinner slices near the edge, where the bending is strongest.
        func cut(_ i: Int) -> CGFloat { e * pow(CGFloat(i) / CGFloat(bands), 1.6) }

        var segs: [Segment] = []
        for i in 0..<bands {
            let a = cut(i), b = cut(i + 1)
            segs.append(Segment(d0: lo + a, d1: lo + b, s0: lo + source(a), s1: lo + source(b)))
        }
        segs.append(Segment(d0: lo + e, d1: hi - e, s0: lo + e, s1: hi - e))
        for i in (0..<bands).reversed() {
            let a = cut(i + 1), b = cut(i)
            segs.append(Segment(d0: hi - a, d1: hi - b, s0: hi - source(a), s1: hi - source(b)))
        }
        return segs
    }

    /// Lays the lens out over `rect` (view coordinates). strength 0 = flat (no bending).
    func layout(rect: CGRect?, strength: CGFloat) {
        guard let rect, strength > 0.001 else {
            cells.forEach { $0.isHidden = true }
            return
        }
        let e = Self.edgeWidth(for: rect)
        guard e >= 2 else {
            cells.forEach { $0.isHidden = true }
            return
        }
        let xs = axis(rect.minX, rect.maxX, edge: e, strength: strength)
        let ys = axis(rect.minY, rect.maxY, edge: e, strength: strength)

        var k = 0
        for (yi, y) in ys.enumerated() {
            for (xi, x) in xs.enumerated() {
                let cell = cells[k], inner = inners[k]
                k += 1
                // The middle is plain, undistorted screen: nothing to draw there.
                if xi == bands && yi == bands { cell.isHidden = true; continue }
                let d = CGRect(x: x.d0, y: y.d0, width: x.d1 - x.d0, height: y.d1 - y.d0)
                let src = CGRect(x: x.s0, y: y.s0, width: x.s1 - x.s0, height: y.s1 - y.s0)
                guard d.width > 0.01, d.height > 0.01, src.width > 0.01, src.height > 0.01 else {
                    cell.isHidden = true
                    continue
                }
                cell.isHidden = false
                let frame = d.insetBy(dx: -0.35, dy: -0.35)     // tiny overlap hides seams
                cell.frame = frame
                let sx = d.width / src.width, sy = d.height / src.height
                inner.frame = CGRect(x: d.minX - src.minX * sx - frame.minX,
                                     y: d.minY - src.minY * sy - frame.minY,
                                     width: imageSize.width * sx,
                                     height: imageSize.height * sy)
            }
        }
    }
}

/// Shows the frozen screen (dimmed and slightly blurred outside the selection),
/// the selection as liquid glass (or a plain outline when effects are off) and
/// macscr's own crosshair pointer.
final class OverlayView: NSView {
    static let intelligenceColors: [CGColor] = [
        NSColor(srgbRed: 0.74, green: 0.51, blue: 0.95, alpha: 1).cgColor,   // purple
        NSColor(srgbRed: 0.96, green: 0.73, blue: 0.92, alpha: 1).cgColor,   // pink
        NSColor(srgbRed: 0.55, green: 0.62, blue: 1.00, alpha: 1).cgColor,   // blue
        NSColor(srgbRed: 1.00, green: 0.40, blue: 0.47, alpha: 1).cgColor,   // coral
        NSColor(srgbRed: 1.00, green: 0.73, blue: 0.44, alpha: 1).cgColor,   // orange
        NSColor(srgbRed: 0.78, green: 0.53, blue: 1.00, alpha: 1).cgColor,   // violet
        NSColor(srgbRed: 0.74, green: 0.51, blue: 0.95, alpha: 1).cgColor,   // purple again (seamless)
    ]

    private let scale: CGFloat
    private let effects: Bool

    private let bgBlurLayer = CALayer()
    private let bgBlurMask = CAShapeLayer()
    private let dimLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()          // plain style
    private let crossShadow = CAShapeLayer()
    private let cross = CAShapeLayer()
    private let sizeLabel: PillLayer
    private let hintLabel: PillLayer

    // Liquid glass selection
    private let shadowLayer = CALayer()
    private let shadowMask = CAShapeLayer()
    private let glassGroup = CALayer()
    private let glassMask = CAShapeLayer()
    private let lens: GlassLensLayer?
    private let edgeLight = CAShapeLayer()
    private let fringeWarm = CAShapeLayer()
    private let fringeCool = CAShapeLayer()
    private let rimLayer = CAGradientLayer()
    private let rimMask = CAShapeLayer()

    // Apple Intelligence style edge glow
    private let bezelOuter = CALayer()              // masked by the bottom-to-top reveal
    private let bezelReveal = CAGradientLayer()
    private let bezelContainer = CALayer()          // the colours, masked by the edge band
    private let bezelGradient = CAGradientLayer()
    private let bezelSheen = CAGradientLayer()      // bright wave running around the edge
    private let bezelMask = CALayer()
    private let bandSharp = CAShapeLayer()
    private let bandSoft = CAShapeLayer()

    // Glass ripple that sweeps up the screen when the overlay opens
    private let rippleGroup = CALayer()
    private let rippleMask = CAGradientLayer()
    private let rippleShine = CAGradientLayer()
    private var rippleStrips: [(cell: CALayer, inner: CALayer)] = []
    private var rippleTimer: Timer?

    private var lensRect: CGRect?
    private var lensStrength: CGFloat = 1
    private var lensTarget: CGFloat = 1
    private var lensTimer: Timer?
    private var searchingState = false
    private var rimSearching = false
    private var revealing = false

    init(frame: NSRect, image: CGImage, scale: CGFloat, effects: Bool) {
        self.scale = scale
        self.effects = effects
        sizeLabel = PillLayer(fontSize: 11, scale: scale)
        hintLabel = PillLayer(fontSize: 13, scale: scale)
        lens = effects ? GlassLensLayer(image: image, size: frame.size, scale: scale) : nil
        super.init(frame: frame)

        let root = CALayer()
        root.contents = image
        root.contentsGravity = .resize
        root.contentsScale = scale
        layer = root
        wantsLayer = true

        if effects {
            // Slightly blurred background outside the selection.
            bgBlurLayer.frame = bounds
            bgBlurLayer.contentsGravity = .resize
            bgBlurMask.frame = bounds
            bgBlurMask.fillRule = .evenOdd
            bgBlurLayer.mask = bgBlurMask
            root.addSublayer(bgBlurLayer)
        }

        if effects {
            setUpRipple(in: root, image: image)
        }

        dimLayer.frame = bounds
        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.45).cgColor
        root.addSublayer(dimLayer)

        if effects {
            setUpBezel(in: root)
            setUpGlass(in: root)
        }

        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.white.cgColor
        borderLayer.lineWidth = 1
        borderLayer.lineJoin = .round
        crossShadow.fillColor = nil
        crossShadow.strokeColor = NSColor.black.withAlphaComponent(0.7).cgColor
        crossShadow.lineWidth = 3
        cross.fillColor = nil
        cross.strokeColor = NSColor.white.cgColor
        cross.lineWidth = 1
        for l in [borderLayer, crossShadow, cross] as [CAShapeLayer] {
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

    private func setUpBezel(in root: CALayer) {
        bezelOuter.frame = bounds
        bezelOuter.opacity = 0
        bezelContainer.frame = bounds
        bezelContainer.opacity = 0.85

        let side = hypot(bounds.width, bounds.height)
        let square = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        bezelGradient.type = .conic
        bezelGradient.colors = Self.intelligenceColors
        bezelGradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        bezelGradient.endPoint = CGPoint(x: 0.5, y: 1)
        bezelGradient.frame = square
        bezelContainer.addSublayer(bezelGradient)

        let clear = NSColor.white.withAlphaComponent(0).cgColor
        bezelSheen.type = .conic
        bezelSheen.colors = [clear, clear, NSColor.white.withAlphaComponent(0.85).cgColor, clear, clear,
                             clear, NSColor.white.withAlphaComponent(0.5).cgColor, clear, clear]
        bezelSheen.locations = [0, 0.18, 0.24, 0.30, 0.5, 0.68, 0.74, 0.80, 1]
        bezelSheen.startPoint = CGPoint(x: 0.5, y: 0.5)
        bezelSheen.endPoint = CGPoint(x: 0.5, y: 1)
        bezelSheen.frame = square
        bezelContainer.addSublayer(bezelSheen)

        // The band hugs the very edge of the screen with square corners, so the corners fill too.
        let edge = CGPath(rect: bounds, transform: nil)
        for (band, width, blur) in [(bandSoft, CGFloat(34), CGFloat(30)), (bandSharp, CGFloat(8), CGFloat(4))] {
            band.frame = bounds
            band.path = edge
            band.fillColor = nil
            band.strokeColor = NSColor.black.cgColor
            band.lineWidth = width
            band.lineJoin = .miter
            band.shadowColor = NSColor.black.cgColor
            band.shadowOpacity = 1
            band.shadowRadius = blur
            band.shadowOffset = .zero
            bezelMask.addSublayer(band)
        }
        bandSoft.opacity = 0.8
        bezelMask.frame = bounds
        bezelContainer.mask = bezelMask
        bezelOuter.addSublayer(bezelContainer)

        // Wipe that reveals the glow from the bottom of the screen upward.
        let h = bounds.height
        bezelReveal.frame = CGRect(x: 0, y: -2 * h, width: bounds.width, height: 2 * h)
        bezelReveal.colors = [NSColor.black.cgColor, NSColor.black.cgColor, clear, clear]
        bezelReveal.locations = [0, 0.55, 0.78, 1]
        bezelReveal.startPoint = CGPoint(x: 0.5, y: 0)
        bezelReveal.endPoint = CGPoint(x: 0.5, y: 1)
        bezelOuter.mask = bezelReveal
        root.addSublayer(bezelOuter)
    }

    private func setUpRipple(in root: CALayer, image: CGImage) {
        rippleGroup.frame = bounds
        rippleGroup.isHidden = true
        let clear = NSColor.black.withAlphaComponent(0).cgColor
        rippleMask.colors = [clear, NSColor.black.cgColor, NSColor.black.cgColor, clear]
        rippleMask.locations = [0, 0.3, 0.7, 1]
        rippleMask.startPoint = CGPoint(x: 0.5, y: 0)
        rippleMask.endPoint = CGPoint(x: 0.5, y: 1)
        rippleGroup.mask = rippleMask
        for _ in 0..<44 {
            let cell = CALayer()
            cell.masksToBounds = true
            let inner = CALayer()
            inner.contents = image
            inner.contentsGravity = .resize
            inner.contentsScale = scale
            cell.addSublayer(inner)
            rippleGroup.addSublayer(cell)
            rippleStrips.append((cell, inner))
        }
        let shine = NSColor.white.withAlphaComponent(0).cgColor
        rippleShine.colors = [shine, NSColor.white.withAlphaComponent(0.16).cgColor, shine]
        rippleShine.startPoint = CGPoint(x: 0.5, y: 0)
        rippleShine.endPoint = CGPoint(x: 0.5, y: 1)
        rippleGroup.addSublayer(rippleShine)
        root.addSublayer(rippleGroup)
    }

    /// A glass-like wave that travels from the bottom of the screen to the top,
    /// bending the content as it passes.
    private func runRipple(duration: TimeInterval) {
        rippleGroup.isHidden = false
        rippleTimer?.invalidate()
        let began = CACurrentMediaTime()
        rippleTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let t = min(1, (CACurrentMediaTime() - began) / duration)
                self.layoutRipple(progress: CGFloat(t))
                if t >= 1 {
                    timer.invalidate()
                    self.rippleGroup.isHidden = true
                }
            }
        }
    }

    private func layoutRipple(progress t: CGFloat) {
        let w = bounds.width, h = bounds.height
        let band = min(h * 0.5, 460)
        let eased = 1 - pow(1 - t, 2.2)                         // fast start, gentle finish
        let center = -band / 2 + (h + band) * eased           // y grows upward
        let amplitude = 16 * (1 - 0.6 * t)
        let wavelength = band / 3
        let spread = band * 0.28
        func shift(_ y: CGFloat) -> CGFloat {
            let u = y - center
            return amplitude * exp(-(u * u) / (2 * spread * spread)) * sin(u / wavelength * 2 * .pi)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let top = center + band / 2, bottom = center - band / 2
        let n = rippleStrips.count
        let stripH = band / CGFloat(n)
        for (i, strip) in rippleStrips.enumerated() {
            let y0 = bottom + CGFloat(i) * stripH, y1 = y0 + stripH
            let s0 = y0 - shift(y0), s1 = y1 - shift(y1)
            guard s1 - s0 > 0.01 else { strip.cell.isHidden = true; continue }
            strip.cell.isHidden = false
            let frame = CGRect(x: 0, y: y0 - 0.3, width: w, height: stripH + 0.6)
            strip.cell.frame = frame
            let sy = stripH / (s1 - s0)
            strip.inner.frame = CGRect(x: 0, y: y0 - s0 * sy - frame.minY, width: w, height: h * sy)
        }
        rippleMask.frame = CGRect(x: 0, y: bottom, width: w, height: top - bottom)
        rippleShine.frame = CGRect(x: 0, y: center - 50, width: w, height: 100)
        rippleShine.opacity = Float(1 - t)
        CATransaction.commit()
    }

    private func setUpGlass(in root: CALayer) {
        shadowLayer.frame = bounds
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = 0.3
        shadowLayer.shadowRadius = 16
        shadowLayer.shadowOffset = CGSize(width: 0, height: -4)
        shadowMask.frame = bounds
        shadowMask.fillRule = .evenOdd
        shadowLayer.mask = shadowMask
        root.addSublayer(shadowLayer)

        glassGroup.frame = bounds
        glassMask.frame = bounds
        glassGroup.mask = glassMask
        if let lens {
            lens.frame = bounds
            glassGroup.addSublayer(lens)
        }

        // Light caught inside the thick edge (only the inner half shows, thanks to the mask).
        edgeLight.fillColor = nil
        edgeLight.strokeColor = NSColor.white.withAlphaComponent(0.10).cgColor
        // Faint colour fringes along the rim (chromatic aberration).
        fringeWarm.fillColor = nil
        fringeWarm.strokeColor = NSColor(srgbRed: 1, green: 0.62, blue: 0.35, alpha: 0.35).cgColor
        fringeWarm.lineWidth = 5.5
        fringeCool.fillColor = nil
        fringeCool.strokeColor = NSColor(srgbRed: 0.4, green: 0.65, blue: 1, alpha: 0.4).cgColor
        fringeCool.lineWidth = 3.5
        for l in [edgeLight, fringeWarm, fringeCool] {
            l.frame = bounds
            l.lineJoin = .round
            glassGroup.addSublayer(l)
        }
        root.addSublayer(glassGroup)

        rimMask.fillColor = nil
        rimMask.strokeColor = NSColor.black.cgColor
        rimLayer.mask = rimMask
        setRim(searching: false)
        root.addSublayer(rimLayer)

        for l in [shadowLayer, glassGroup, rimLayer] { l.isHidden = true }
    }

    private func setRim(searching: Bool) {
        if searching {
            rimLayer.colors = Self.intelligenceColors
            rimLayer.locations = nil
            rimMask.lineWidth = 3
        } else {
            rimLayer.colors = [NSColor.white.withAlphaComponent(0.9).cgColor,
                               NSColor.white.withAlphaComponent(0.35).cgColor,
                               NSColor.white.withAlphaComponent(0.2).cgColor,
                               NSColor.white.withAlphaComponent(0.65).cgColor]
            rimLayer.locations = [0, 0.4, 0.6, 1]
            rimMask.lineWidth = 1.4
        }
        rimLayer.startPoint = CGPoint(x: 0, y: 1)
        rimLayer.endPoint = CGPoint(x: 1, y: 0)
    }

    func setBlurredImage(_ image: CGImage?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bgBlurLayer.contents = image
        CATransaction.commit()
    }

    // MARK: Animations

    private func fade(_ layer: CALayer, to value: Float, duration: CFTimeInterval) {
        let from = layer.presentation()?.opacity ?? layer.opacity
        layer.opacity = value
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = from
        anim.toValue = value
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(anim, forKey: "fade")
    }

    /// Screen darkens (and blurs), and with effects the rainbow edge glow sweeps in.
    func playIntro() {
        let dimIn = CABasicAnimation(keyPath: "opacity")
        dimIn.fromValue = 0
        dimIn.toValue = 1
        dimIn.duration = 0.28
        dimIn.timingFunction = CAMediaTimingFunction(name: .easeOut)
        dimLayer.add(dimIn, forKey: "intro")

        guard effects else { return }
        bgBlurLayer.add(dimIn, forKey: "intro")

        // Glow rises from the bottom of the screen…
        bezelOuter.opacity = 1
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0
        fadeIn.toValue = 1
        fadeIn.duration = 0.25
        bezelOuter.add(fadeIn, forKey: "intro")

        let h = bounds.height
        bezelReveal.position = CGPoint(x: bounds.midX, y: h)
        let wipe = CABasicAnimation(keyPath: "position.y")
        wipe.fromValue = -h
        wipe.toValue = h
        wipe.duration = 1.0
        wipe.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.25, 1)
        bezelReveal.add(wipe, forKey: "intro")

        // …swells, then settles…
        for (band, values) in [(bandSoft, [10.0, 70.0, 34.0]), (bandSharp, [2.0, 16.0, 8.0])] {
            let swell = CAKeyframeAnimation(keyPath: "lineWidth")
            swell.values = values
            swell.keyTimes = [0, 0.35, 1]
            swell.duration = 1.5
            swell.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut)]
            band.add(swell, forKey: "intro")
        }

        // …and keeps flowing: colours turn, a bright wave runs around, the glow breathes.
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi
        spin.duration = 6
        spin.repeatCount = .infinity
        bezelGradient.add(spin, forKey: "spin")

        let wave = CABasicAnimation(keyPath: "transform.rotation.z")
        wave.fromValue = 0
        wave.toValue = 2 * Double.pi
        wave.duration = 3.2
        wave.repeatCount = .infinity
        bezelSheen.add(wave, forKey: "wave")

        let breathe = CABasicAnimation(keyPath: "opacity")
        breathe.fromValue = 0.8
        breathe.toValue = 0.45
        breathe.duration = 1.6
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.beginTime = CACurrentMediaTime() + 1.5
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        bandSoft.add(breathe, forKey: "breathe")

        // Glass ripple sweeping up the screen with it.
        runRipple(duration: 1.1)
    }

    /// Animates the edge bending in (1) or flattening out (0).
    private func animateLens(to target: CGFloat, duration: TimeInterval) {
        lensTarget = target
        lensTimer?.invalidate()
        let start = lensStrength
        let began = CACurrentMediaTime()
        lensTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let t = min(1, (CACurrentMediaTime() - began) / max(duration, 0.001))
                let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
                self.lensStrength = start + (target - start) * CGFloat(eased)
                self.applyLens()
                if t >= 1 { timer.invalidate() }
            }
        }
    }

    private func applyLens() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lens?.layout(rect: lensRect, strength: lensStrength)
        let glow = Float(lensStrength)
        edgeLight.opacity = glow
        fringeWarm.opacity = glow
        fringeCool.opacity = glow
        rimLayer.opacity = 0.45 + 0.55 * glow
        CATransaction.commit()
    }

    /// The glass flattens out to show the selection exactly as it will be saved.
    func playReveal(duration: CFTimeInterval) {
        guard effects else { return }
        revealing = true
        animateLens(to: 0, duration: duration)
        fade(bezelOuter, to: 0, duration: duration)
        hintLabel.isHidden = true
    }

    // MARK: Update

    private func glassPath(for shape: SelectionShape) -> CGPath {
        switch shape {
        case .rect(let r):
            guard effects else { return CGPath(rect: r, transform: nil) }
            let radius = min(GlassLensLayer.edgeWidth(for: r) * 1.1, r.width / 2, r.height / 2)
            return CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        case .lasso:
            return shape.path(closed: true)
        }
    }

    /// - Parameter glassActive: true while dragging (edges bend); false shows the plain content.
    func update(cursor: NSPoint?, selection: SelectionShape?, drawing: Bool,
                glassActive: Bool, searching: Bool, hint: String?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let outside = CGMutablePath()
        outside.addRect(bounds)
        var hasSelection = false
        if let shape = selection, shape.bounds.width > 0 || shape.bounds.height > 0 {
            hasSelection = true
            let path = glassPath(for: shape)
            outside.addPath(path)
            let b = shape.bounds

            if effects {
                for l in [shadowLayer, glassGroup, rimLayer] { l.isHidden = false }
                shadowLayer.shadowPath = path
                shadowMask.path = outside
                glassMask.path = path
                if case .rect(let r) = shape { lensRect = r } else { lensRect = nil }   // freeform: rim only
                let e = GlassLensLayer.edgeWidth(for: b)
                edgeLight.lineWidth = max(2, e * 1.4)
                for l in [edgeLight, fringeWarm, fringeCool] { l.path = path }

                let rimFrame = b.insetBy(dx: -2, dy: -2)
                rimLayer.frame = rimFrame
                rimMask.frame = rimLayer.bounds
                var shift = CGAffineTransform(translationX: -rimFrame.minX, y: -rimFrame.minY)
                rimMask.path = path.copy(using: &shift)
                if searching != rimSearching {
                    rimSearching = searching
                    setRim(searching: searching)
                }
                borderLayer.isHidden = true
            } else {
                if case .rect(let r) = shape {
                    borderLayer.path = CGPath(rect: r.insetBy(dx: -0.5, dy: -0.5), transform: nil)
                } else {
                    borderLayer.path = shape.path(closed: !drawing)
                }
                borderLayer.strokeColor = searching ? NSColor.systemBlue.cgColor : NSColor.white.cgColor
                borderLayer.lineWidth = searching ? 2 : 1
                borderLayer.isHidden = false
            }

            if b.width >= 1 && b.height >= 1 {
                let size = sizeLabel.setText("\(Int((b.width * scale).rounded())) × \(Int((b.height * scale).rounded()))")
                var origin = CGPoint(x: b.minX, y: b.minY - size.height - 8)
                if origin.y < 2 { origin.y = b.minY + 8 }
                origin.x = min(max(origin.x, 2), bounds.maxX - size.width - 2)
                sizeLabel.frame = CGRect(origin: origin, size: size)
            } else {
                sizeLabel.isHidden = true
            }
        } else {
            borderLayer.isHidden = true
            sizeLabel.isHidden = true
            lensRect = nil
            if effects { for l in [shadowLayer, glassGroup, rimLayer] { l.isHidden = true } }
        }
        dimLayer.path = outside
        if effects { bgBlurMask.path = outside }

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

        if let hint, !revealing {
            let size = hintLabel.setText(hint)
            hintLabel.frame = CGRect(x: (bounds.width - size.width) / 2,
                                     y: bounds.maxY - size.height - 60,
                                     width: size.width, height: size.height)
        } else {
            hintLabel.isHidden = true
        }
        CATransaction.commit()

        guard effects, !revealing else { return }
        // Glass bends while you drag and flattens when you let go (non-Insta Snap).
        let target: CGFloat = (hasSelection && glassActive) ? 1 : (hasSelection ? 0 : 1)
        if target != lensTarget {
            animateLens(to: target, duration: target > 0 ? 0.15 : 0.45)
        } else if lensTimer?.isValid != true {
            applyLens()
        }
        if searching != searchingState {
            searchingState = searching
            fade(bezelContainer, to: searching ? 1 : 0.85, duration: 0.25)
        }
    }
}

/// Soft trackpad taps (Force Touch trackpads only, and only felt while touching it).
@MainActor
enum Haptics {
    /// A few light pulses that follow the glass wave rising up the screen.
    static func ripple() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        for delay in [0.16, 0.34, 0.56] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            }
        }
    }

    static func tap() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}
