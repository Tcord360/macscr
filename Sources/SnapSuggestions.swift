import Cocoa

/// Finds things on a frozen screen you may want a picture of: windows, and the photos,
/// videos, cards and pop-ups inside them. Everything is worked out on this Mac.
enum SnapSuggestions {
    /// A window as it was when the screen was frozen, front to back. Global Cocoa coordinates.
    struct WindowArea {
        let id: CGWindowID
        let frame: NSRect
    }

    /// Something to click. In Mission Control it's a whole window, captured at its real size.
    struct Area {
        let frame: NSRect
        var window: CGWindowID? = nil
    }

    private static let minimumSize = CGSize(width: 90, height: 60)       // points
    private static let maximumCount = 30

    // MARK: Windows

    /// Call right when the screens are grabbed, before the overlay is in the list.
    /// In Mission Control, the frames are those of the small windows you see.
    static func windowsOnScreen() -> (windows: [WindowArea], missionControl: Bool) {
        guard let main = NSScreen.screens.first?.frame,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return ([], false) }
        let menuLevel = NSWindow.Level.popUpMenu.rawValue
        // While Mission Control is open, a screen-sized window below the Dock's level covers the
        // screen: the Dock's own, or on macOS 27 WindowManager's.
        let system = ["Dock", "WindowManager"]
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let missionControl = list.contains { info in
            guard system.contains(info[kCGWindowOwnerName as String] as? String ?? ""),
                  let layer = info[kCGWindowLayer as String] as? Int, (1..<dockLevel).contains(layer),
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds) else { return false }
            return NSScreen.screens.contains { $0.frame.width == r.width && $0.frame.height == r.height }
        }
        let windows: [WindowArea] = list.compactMap { info in
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  !system.contains(info[kCGWindowOwnerName as String] as? String ?? ""),
                  let id = info[kCGWindowNumber as String] as? CGWindowID,
                  (0..<dockLevel).contains(layer) || layer == menuLevel,        // not the Dock or the menu bar
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.1,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: bounds) else { return nil }
            let frame = NSRect(x: r.minX, y: main.maxY - r.maxY, width: r.width, height: r.height)
            return WindowArea(id: id, frame: frame)
        }
        return (windows, missionControl)
    }

    /// The windows that have something to see, with frames that fit it. `parts` is from
    /// `WindowShot.visibleParts`. Mission Control's small frames are kept as they are.
    static func visible(_ windows: [WindowArea], parts: [CGWindowID: CGRect?], trim: Bool) -> [WindowArea] {
        windows.compactMap { window in
            guard let entry = parts[window.id] else { return window }
            guard let part = entry else { return nil }
            guard trim else { return window }
            let f = window.frame
            return WindowArea(id: window.id, frame: NSRect(
                x: f.minX + (part.minX * f.width).rounded(), y: f.maxY - (part.maxY * f.height).rounded(),
                width: (part.width * f.width).rounded(), height: (part.height * f.height).rounded()))
        }
    }

    /// The small windows Mission Control shows on a display.
    static func missionControlWindows(_ windows: [WindowArea], on display: NSRect) -> [Area] {
        windows.compactMap { w in
            let r = w.frame.intersection(display)
            // Nothing is shown screen-sized there: that's something lying over it.
            guard r.width >= 24, r.height >= 24, area(r) < area(display) * 0.92 else { return nil }
            return Area(frame: r, window: w.id)
        }
    }

    /// The windows on one display that are (almost) completely visible.
    private static func visibleWindows(_ windows: [WindowArea], on display: NSRect) -> [NSRect] {
        var result: [NSRect] = []
        for (i, window) in windows.enumerated() {
            let r = window.frame.intersection(display)
            // Practically the whole screen: double-click does that.
            guard isBigEnough(r), area(r) < area(display) * 0.92 else { continue }
            let steps = 12
            let dx = r.width / CGFloat(steps), dy = r.height / CGFloat(steps)
            var visible = 0
            for a in 0..<steps {
                for b in 0..<steps {
                    let x = r.minX + dx * (CGFloat(a) + 0.5)
                    let y = r.minY + dy * (CGFloat(b) + 0.5)
                    let p = NSPoint(x: x, y: y)
                    if !windows[..<i].contains(where: { $0.frame.contains(p) }) { visible += 1 }
                }
            }
            if visible * 10 >= steps * steps * 8 { result.append(r) }
        }
        return result
    }

    private static func area(_ r: NSRect) -> CGFloat { r.width * r.height }

    private static func isBigEnough(_ r: NSRect) -> Bool {
        r.width >= minimumSize.width && r.height >= minimumSize.height
    }

    // MARK: All suggestions

    /// Suggested areas on a display, in global Cocoa coordinates. `usable` is the display
    /// without the menu bar and the Dock. Takes a moment: call it
    /// off the main thread.
    static func find(in image: CGImage, scale: CGFloat, display: NSRect, usable: NSRect,
                     windows: [WindowArea]) -> [NSRect] {
        var result = visibleWindows(windows, on: display)
        let limit = area(display) * 0.92
        var inPicture: [NSRect] = framedAreas(in: image, scale: scale).map { (r: CGRect) -> NSRect in
            let x = display.minX + r.minX / scale, y = display.maxY - r.maxY / scale
            return NSRect(x: x, y: y, width: r.width / scale, height: r.height / scale)
        }
        inPicture = inPicture.filter { isBigEnough($0) && area($0) < limit && usable.contains(NSPoint(x: $0.midX, y: $0.midY)) }
        inPicture.sort { area($0) > area($1) }
        for r in inPicture where result.count < maximumCount {
            if !result.contains(where: { overlap($0, r) > 0.85 }) { result.append(r) }
        }
        return result
    }

    /// Shared area as a part of the combined area.
    private static func overlap(_ a: NSRect, _ b: NSRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let shared = area(i)
        return shared / (area(a) + area(b) - shared)
    }

    /// The suggestion for a click at `p`: the smallest one there.
    static func suggestion(at p: NSPoint, in areas: [Area]) -> Area? {
        areas.filter { $0.frame.contains(p) }.min { area($0.frame) < area($1.frame) }
    }

    // MARK: Areas in the picture

    /// Rectangles that stand out from an even background around them, like a photo on a page.
    ///
    /// Neighbouring pixels of (nearly) the same colour are joined into regions. Each large
    /// region is a background; whatever it completely surrounds and that is shaped like a
    /// rectangle is a result. Pixel coordinates, origin top-left.
    private static func framedAreas(in image: CGImage, scale: CGFloat) -> [CGRect] {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data else { return [] }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)

        /// Largest difference in one colour channel between two pixels.
        func difference(_ x1: Int, _ y1: Int, _ x2: Int, _ y2: Int) -> Int {
            let a = pixels + (y1 * width + x1) * 4, b = pixels + (y2 * width + x2) * 4
            let red = abs(Int(a[0]) - Int(b[0]))
            let green = abs(Int(a[1]) - Int(b[1]))
            let blue = abs(Int(a[2]) - Int(b[2]))
            return max(red, green, blue)
        }

        // Look at one pixel per point, or fewer on very large screens.
        var step = max(1, Int(scale.rounded()))
        while (width / step) * (height / step) > 4_000_000 { step += 1 }
        let w = width / step, h = height / step
        guard w > 2, h > 2 else { return [] }

        // 1. Join neighbours of the same colour.
        let tolerance = 2           // more, and a card's soft shadow blends the card into the page
        let parent = UnsafeMutablePointer<Int32>.allocate(capacity: w * h)
        defer { parent.deallocate() }
        func root(_ i: Int) -> Int {
            var i = i
            while Int(parent[i]) != i {
                parent[i] = parent[Int(parent[i])]
                i = Int(parent[i])
            }
            return i
        }
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                parent[i] = Int32(i)
                if x > 0, difference(x * step, y * step, (x - 1) * step, y * step) <= tolerance {
                    parent[i] = Int32(root(i - 1))
                }
                if y > 0, difference(x * step, y * step, x * step, (y - 1) * step) <= tolerance {
                    let a = root(i), b = root(i - w)
                    if a != b { parent[max(a, b)] = Int32(min(a, b)) }
                }
            }
        }

        // 2. The large regions are the backgrounds.
        let areas = UnsafeMutablePointer<Int32>.allocate(capacity: w * h)
        defer { areas.deallocate() }
        areas.initialize(repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let r = root(i)
            parent[i] = Int32(r)
            areas[r] += 1
        }
        struct Box { var x0 = Int.max, y0 = Int.max, x1 = -1, y1 = -1 }
        var boxes: [Int32: Box] = [:]
        for i in 0..<(w * h) where areas[i] >= 6000 { boxes[Int32(i)] = Box() }
        for y in 0..<h {
            var x = 0
            while x < w {
                let id = parent[y * w + x]
                let start = x
                while x < w, parent[y * w + x] == id { x += 1 }
                guard areas[Int(id)] >= 6000, var b = boxes[id] else { continue }
                b.x0 = min(b.x0, start); b.x1 = max(b.x1, x - 1)
                b.y0 = min(b.y0, y); b.y1 = max(b.y1, y)
                boxes[id] = b
            }
        }

        // 3. Find what each background surrounds.
        let seen = UnsafeMutablePointer<Int32>.allocate(capacity: w * h)
        defer { seen.deallocate() }
        seen.initialize(repeating: -1, count: w * h)
        let minW = Int(minimumSize.width * scale) / step, minH = Int(minimumSize.height * scale) / step
        let shadow = Int(16 * scale) / step             // smaller than a title bar, which stays
        var budget = w * h * 8                          // keeps very busy screens quick
        var stack: [Int32] = []
        var result: [CGRect] = []
        for (id, b) in boxes.sorted(by: { areas[Int($0.key)] > areas[Int($1.key)] }) {
            let size = (b.x1 - b.x0 + 1) * (b.y1 - b.y0 + 1)
            guard b.x1 - b.x0 > minW, b.y1 - b.y0 > minH, size <= budget else { continue }
            budget -= size
            for y in b.y0...b.y1 {
                for x in b.x0...b.x1 {
                    let first = y * w + x
                    if parent[first] == id || seen[first] == id { continue }
                    var found = Box(), count = 0
                    seen[first] = id
                    stack.append(Int32(first))
                    while let top = stack.popLast() {
                        let i = Int(top), px = i % w, py = i / w
                        count += 1
                        found.x0 = min(found.x0, px); found.x1 = max(found.x1, px)
                        found.y0 = min(found.y0, py); found.y1 = max(found.y1, py)
                        if px > b.x0, parent[i - 1] != id, seen[i - 1] != id { seen[i - 1] = id; stack.append(top - 1) }
                        if px < b.x1, parent[i + 1] != id, seen[i + 1] != id { seen[i + 1] = id; stack.append(top + 1) }
                        if py > b.y0, parent[i - w] != id, seen[i - w] != id { seen[i - w] = id; stack.append(top - Int32(w)) }
                        if py < b.y1, parent[i + w] != id, seen[i + w] != id { seen[i + w] = id; stack.append(top + Int32(w)) }
                    }
                    let fw = found.x1 - found.x0 + 1, fh = found.y1 - found.y0 + 1
                    guard fw >= minW, fh >= minH, count * 100 >= fw * fh * 92,
                          found.x0 > b.x0, found.x1 < b.x1, found.y0 > b.y0, found.y1 < b.y1 else { continue }
                    // A card that is mostly one colour: leave out the shadow around it.
                    let card = boxes.first { other, c in
                        other != id && Int(areas[Int(other)]) * 4 >= fw * fh * 3
                            && (0...shadow).contains(c.x0 - found.x0) && (0...shadow).contains(found.x1 - c.x1)
                            && (0...shadow).contains(c.y0 - found.y0) && (0...shadow).contains(found.y1 - c.y1)
                    }?.value ?? found
                    result.append(exact(card.x0, card.y0, card.x1, card.y1))
                }
            }
        }

        /// The precise pixel edges of an area found with one pixel in every `step`.
        func exact(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> CGRect {
            func edge(from: Int, to: Int, along: ClosedRange<Int>, vertical: Bool, preferLast: Bool) -> Int {
                guard to > from else { return from }
                var best = from, bestScore = -1
                for e in from...to {
                    var score = 0
                    for s in 0..<64 {
                        let t = along.lowerBound + (along.upperBound - along.lowerBound) * (s + 1) / 65
                        score += vertical ? difference(e - 1, t, e, t) : difference(t, e - 1, t, e)
                    }
                    if score > bestScore || (preferLast && score == bestScore) { (best, bestScore) = (e, score) }
                }
                return best
            }
            let ys = (y0 * step)...(y1 * step), xs = (x0 * step)...(x1 * step)
            let left = edge(from: (x0 - 1) * step + 1, to: x0 * step, along: ys, vertical: true, preferLast: false)
            let top = edge(from: (y0 - 1) * step + 1, to: y0 * step, along: xs, vertical: false, preferLast: false)
            let right = edge(from: x1 * step + 1, to: (x1 + 1) * step, along: ys, vertical: true, preferLast: true)
            let bottom = edge(from: y1 * step + 1, to: (y1 + 1) * step, along: xs, vertical: false, preferLast: true)
            return CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        return result
    }
}
