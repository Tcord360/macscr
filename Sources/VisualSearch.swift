import Cocoa
import VisionKit

/// Remembers which app you were in when a results window opens, and goes back to it
/// when the last one closes (instead of macOS bringing up macscr's Settings window).
@MainActor
enum FocusReturn {
    private static var previous: NSRunningApplication?

    /// Call just before a results window activates macscr.
    static func remember() {
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previous = front
        }
    }

    /// The app to go back to, when it's already known (macscr may be frontmost by now).
    static func remember(_ app: NSRunningApplication) {
        previous = app
    }

    /// Call when a results window closes; `othersOpen` = other results windows still open.
    static func restore(othersOpen: Bool) {
        guard !othersOpen, let app = previous, !app.isTerminated else { return }
        previous = nil
        NSApp.yieldActivation(to: app)
        app.activate(options: [])
    }
}

/// ⌘ + select: search the selection instead of copying/saving it.
@MainActor
enum VisualSearch {
    static func run(_ image: CGImage, scale: CGFloat) {
        switch Settings.searchProvider {
        case .googleLens: GoogleLens.search(image)
        case .siri: LookUpPanel.show(image, scale: scale)
        }
    }

    static func pngData(_ image: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}

// MARK: - Google Lens

/// Google Lens. In the browser the upload has to come from the browser itself
/// (Lens ties results to the session that uploaded the image), so macscr writes
/// a small local page that posts the image to Lens and opens it.
@MainActor
enum GoogleLens {
    /// Opens macscr's Lens chat window.
    static func search(_ image: CGImage) {
        LensChatWindow.show(image: image)
    }

    /// Opens Google Lens with the image in the default browser.
    static func openInBrowser(_ png: Data) {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("macscr-lens", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let page = dir.appendingPathComponent("lens-\(UUID().uuidString).html")
        let lang = (Locale.preferredLanguages.first ?? "en").replacingOccurrences(of: "\"", with: "")

        let html = """
        <!doctype html>
        <html><head><meta charset="utf-8"><title>Google Lens · macscr</title>
        <style>
          body { margin: 0; height: 100vh; display: flex; flex-direction: column; align-items: center;
                 justify-content: center; gap: 16px; background: #202124; color: #e8eaed;
                 font: 15px -apple-system, system-ui, sans-serif; text-align: center; }
          img { max-width: 60vw; max-height: 50vh; border-radius: 8px; }
          button { font: inherit; padding: 8px 18px; border-radius: 18px; border: 0;
                   background: #8ab4f8; color: #202124; cursor: pointer; }
        </style></head>
        <body>
          <p id="msg">Opening Google Lens…</p>
          <img id="preview" alt="">
          <form id="f" method="POST" enctype="multipart/form-data">
            <input type="file" name="encoded_image" id="file" hidden>
            <button type="submit" id="go" hidden>Search with Google Lens</button>
          </form>
        <script>
          const data = "\(png.base64EncodedString())";
          const bytes = Uint8Array.from(atob(data), c => c.charCodeAt(0));
          const blob = new Blob([bytes], { type: "image/png" });
          document.getElementById("preview").src = URL.createObjectURL(blob);
          const form = document.getElementById("f");
          form.action = "https://lens.google.com/v3/upload?ep=ccm&hl=\(lang)&st=" + Date.now();
          try {
            const dt = new DataTransfer();
            dt.items.add(new File([blob], "screenshot.png", { type: "image/png" }));
            document.getElementById("file").files = dt.files;
            form.submit();
          } catch (e) {
            document.getElementById("msg").textContent =
              "Your browser didn't allow the automatic upload. Drag this image onto lens.google.com instead.";
          }
        </script>
        </body></html>
        """

        do {
            try html.write(to: page, atomically: true, encoding: .utf8)
        } catch {
            fallback(png)
            return
        }
        NSWorkspace.shared.open(page)

        // The page is only needed for a moment; tidy up later.
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
            try? FileManager.default.removeItem(at: page)
        }
    }

    private static func fallback(_ png: Data) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        if let url = URL(string: "https://lens.google.com/") {
            NSWorkspace.shared.open(url)
        }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Paste the image into Google Lens"
        alert.informativeText = "macscr couldn't open Google Lens with the image directly, so it's on your clipboard. Press ⌘V on the Google Lens page."
        alert.runModal()
    }
}

// MARK: - Visual Look Up (Siri knowledge, Live Text)

@MainActor
final class LookUpPanel: NSObject, NSWindowDelegate {
    private static var openPanels: [LookUpPanel] = []
    private static var spareAnalyzer: ImageAnalyzer?

    /// Create the image analyser while the overlay is open, so Visual Look Up starts faster.
    static func prewarm() {
        guard spareAnalyzer == nil, ImageAnalyzer.isSupported else { return }
        spareAnalyzer = ImageAnalyzer()
    }

    static func discardPrewarmed() {
        spareAnalyzer = nil
    }

    private static func takeAnalyzer() -> ImageAnalyzer {
        if let a = spareAnalyzer {
            spareAnalyzer = nil
            return a
        }
        return ImageAnalyzer()
    }

    private let image: CGImage
    private let window: NSWindow
    private let imageView = NSImageView()
    private let overlay = ImageAnalysisOverlayView()
    private let status = NSTextField(labelWithString: "Analyzing…")

    static func show(_ image: CGImage, scale: CGFloat) {
        let panel = LookUpPanel(image: image, scale: scale)
        openPanels.append(panel)
        panel.present()
    }

    private init(image: CGImage, scale: CGFloat) {
        self.image = image

        // Size to the screenshot, but fit on screen.
        let visible = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1200, height: 800)
        var size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let fit = min(1, (visible.width * 0.8) / size.width, (visible.height * 0.8 - 50) / size.height)
        size = NSSize(width: max(size.width * fit, 420), height: max(size.height * fit, 220))
        let barHeight: CGFloat = 46

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height + barHeight),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Visual Look Up"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.delegate = self

        guard let content = window.contentView else { return }

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.image = NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) / scale,
                                                               height: CGFloat(image.height) / scale))
        // Never let the picture's own size stretch the window: it scales to fit instead.
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            imageView.setContentCompressionResistancePriority(.defaultLow, for: axis)
            imageView.setContentHuggingPriority(.defaultLow, for: axis)
        }
        overlay.trackingImageView = imageView

        status.lineBreakMode = .byTruncatingTail
        status.maximumNumberOfLines = 1
        status.cell?.truncatesLastVisibleLine = true
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        status.setContentHuggingPriority(.init(1), for: .horizontal)

        let copyButton = NSButton(title: "Copy", target: self, action: #selector(copyImage))
        let lensButton = NSButton(title: "Google Lens", target: self, action: #selector(openInLens))
        for b in [copyButton, lensButton] {
            b.bezelStyle = .rounded
            b.setContentCompressionResistancePriority(.required, for: .horizontal)
            b.setContentHuggingPriority(.required, for: .horizontal)
        }

        for v in [imageView, overlay, status, copyButton, lensButton] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: content.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: copyButton.topAnchor, constant: -10),

            overlay.topAnchor.constraint(equalTo: imageView.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),

            lensButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            lensButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            copyButton.trailingAnchor.constraint(equalTo: lensButton.leadingAnchor, constant: -6),
            copyButton.centerYAnchor.constraint(equalTo: lensButton.centerYAnchor),

            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            status.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -10),
            status.centerYAnchor.constraint(equalTo: lensButton.centerYAnchor),
        ])
        window.setContentSize(NSSize(width: size.width, height: size.height + barHeight))
        window.minSize = NSSize(width: 420, height: 240)
    }

    private func present() {
        FocusReturn.remember()
        NSApp.activate()
        window.center()
        window.makeKeyAndOrderFront(nil)
        analyze()
    }

    private func analyze() {
        guard ImageAnalyzer.isSupported else {
            status.stringValue = "Visual Look Up isn't available on this Mac."
            return
        }
        Task {
            do {
                let analyzer = LookUpPanel.takeAnalyzer()
                let config = ImageAnalyzer.Configuration([.text, .machineReadableCode, .visualLookUp])
                let analysis = try await analyzer.analyze(image, orientation: .up, configuration: config)
                overlay.analysis = analysis
                overlay.preferredInteractionTypes = .automatic
                defer { self.status.toolTip = self.status.stringValue }
                if analysis.hasResults(for: .visualLookUp) {
                    status.stringValue = "Click the highlighted subject or ⓘ to look it up. Select text to copy or translate."
                } else if analysis.hasResults(for: .text) {
                    status.stringValue = "No subject to look up. You can select text to copy or translate."
                } else {
                    status.stringValue = "Nothing to look up was found. Try Google Lens."
                }
            } catch {
                status.stringValue = "Couldn't analyze the image."
            }
        }
    }

    @objc private func copyImage() {
        guard let png = VisualSearch.pngData(image) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        status.stringValue = "Copied to clipboard."
    }

    @objc private func openInLens() {
        GoogleLens.search(image)
    }

    func windowWillClose(_ notification: Notification) {
        LookUpPanel.openPanels.removeAll { $0 === self }
        FocusReturn.restore(othersOpen: !LookUpPanel.openPanels.isEmpty || LensChatWindow.hasOpenWindows)
    }

    static var hasOpenPanels: Bool { !openPanels.isEmpty }
}
