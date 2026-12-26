import Cocoa
import ScreenCaptureKit

/// A picture of one window by itself, at its real size: also when Mission Control shows it
/// small, and without whatever is in front of it.
enum WindowShot {
    /// `canvas`: pixels, larger than any window.
    static func capture(_ id: CGWindowID, canvas: CGSize) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let window = content.windows.first(where: { $0.windowID == id }) else { return nil }
        let config = SCStreamConfiguration()
        // Without scaling, the window is drawn at its own size in the corner of the canvas.
        // (Its real size can't be asked for: in Mission Control macOS only tells the small one.)
        config.width = Int(canvas.width)
        config.height = Int(canvas.height)
        config.scalesToFit = false
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        config.backgroundColor = .clear
        let filter = SCContentFilter(desktopIndependentWindow: window)
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        else { return nil }
        return trimmed(image)
    }

    /// Where each window has something to see, as fractions of the window (origin top-left).
    /// Many popups sit in a much larger, empty window, and some apps keep an invisible window
    /// over the whole screen: that one gets `nil`. Windows macOS won't show aren't listed.
    static func visibleParts(of windows: [(id: CGWindowID, size: CGSize)]) async -> [CGWindowID: CGRect?] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        else { return [:] }
        return await withTaskGroup(of: (CGWindowID, CGRect??).self) { group in
            for (id, size) in windows.prefix(40) {
                guard let window = content.windows.first(where: { $0.windowID == id }) else { continue }
                group.addTask {
                    let config = SCStreamConfiguration()
                    config.width = max(Int(size.width), 1)
                    config.height = max(Int(size.height), 1)
                    config.ignoreShadowsSingleWindow = true
                    config.showsCursor = false
                    config.backgroundColor = .clear
                    let filter = SCContentFilter(desktopIndependentWindow: window)
                    guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter,
                                                                                  configuration: config)
                    else { return (id, nil) }
                    // Shadows a window draws itself are fainter than this.
                    guard let r = opaqueBounds(of: image, above: 80) else { return (id, .some(nil)) }
                    let w = CGFloat(image.width), h = CGFloat(image.height)
                    return (id, CGRect(x: r.minX / w, y: r.minY / h, width: r.width / w, height: r.height / h))
                }
            }
            var parts: [CGWindowID: CGRect?] = [:]
            for await (id, part) in group {
                if let part { parts.updateValue(part, forKey: id) }
            }
            return parts
        }
    }

    /// Cuts off the empty (transparent) part around the window.
    private static func trimmed(_ image: CGImage) -> CGImage? {
        opaqueBounds(of: image, above: 8).flatMap { image.cropping(to: $0) }
    }

    /// The pixels more opaque than `limit`, origin top-left.
    private static func opaqueBounds(of image: CGImage, above limit: UInt8) -> CGRect? {
        let w = image.width, h = image.height
        guard w > 0, h > 0,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
              let data = ctx.data else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let alpha = data.assumingMemoryBound(to: UInt8.self)
        var x0 = w, y0 = h, x1 = -1, y1 = -1
        for y in 0..<h {
            let row = alpha + y * w
            var first = 0
            while first < w, row[first] <= limit { first += 1 }
            if first == w { continue }
            var last = w - 1
            while row[last] <= limit { last -= 1 }
            x0 = min(x0, first); x1 = max(x1, last)
            y0 = min(y0, y); y1 = y
        }
        guard x1 - x0 > 8, y1 - y0 > 8 else { return nil }
        return CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }
}
