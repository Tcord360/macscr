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

    /// Cuts off the empty (transparent) part around the window.
    private static func trimmed(_ image: CGImage) -> CGImage? {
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
            while first < w, row[first] <= 8 { first += 1 }
            if first == w { continue }
            var last = w - 1
            while row[last] <= 8 { last -= 1 }
            x0 = min(x0, first); x1 = max(x1, last)
            y0 = min(y0, y); y1 = y
        }
        guard x1 - x0 > 8, y1 - y0 > 8 else { return nil }
        return image.cropping(to: CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1))
    }
}
