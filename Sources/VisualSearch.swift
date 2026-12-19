import Cocoa
import VisionKit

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

@MainActor
enum GoogleLens {
    static func search(_ image: CGImage) {
        guard let png = VisualSearch.pngData(image) else { return }
        Task {
            if let url = await upload(png) {
                NSWorkspace.shared.open(url)
            } else {
                fallback(png)
            }
        }
    }

    /// Uploads the image the same way lens.google.com does and returns the results page.
    private static func upload(_ png: Data) async -> URL? {
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let lang = Locale.preferredLanguages.first ?? "en"
        guard let endpoint = URL(string: "https://lens.google.com/v3/upload?hl=\(lang)&st=\(ms)") else { return nil }

        let boundary = "macscr-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"encoded_image\"; filename=\"screenshot.png\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/png\r\n\r\n".data(using: .utf8)!)
        body.append(png)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30

        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }

        // Normal case: Lens answers with a redirect to the results page.
        if (300..<400).contains(http.statusCode),
           let location = http.value(forHTTPHeaderField: "Location"),
           let url = URL(string: location, relativeTo: endpoint)?.absoluteURL {
            return url
        }
        // Otherwise look for a results link in the page.
        if http.statusCode == 200, let html = String(data: data, encoding: .utf8),
           let range = html.range(of: #"https://(lens|www)\.google\.[a-z.]+/search\?[^"'\s<>]*"#, options: .regularExpression) {
            let link = html[range].replacingOccurrences(of: "&amp;", with: "&")
            return URL(string: link)
        }
        return nil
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
        alert.informativeText = "macscr couldn't send the image to Google Lens directly, so it's on your clipboard. Press ⌘V on the Google Lens page."
        alert.runModal()
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            nil
        }
    }
}

// MARK: - Visual Look Up (Siri knowledge, Live Text)

@MainActor
final class LookUpPanel: NSObject, NSWindowDelegate {
    private static var openPanels: [LookUpPanel] = []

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

        let content = NSView(frame: NSRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size))
        window.contentView = content

        imageView.frame = NSRect(x: 0, y: barHeight, width: content.bounds.width, height: content.bounds.height - barHeight)
        imageView.autoresizingMask = [.width, .height]
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.image = NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) / scale,
                                                               height: CGFloat(image.height) / scale))
        content.addSubview(imageView)

        overlay.frame = imageView.frame
        overlay.autoresizingMask = [.width, .height]
        overlay.trackingImageView = imageView
        content.addSubview(overlay)

        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let copyButton = NSButton(title: "Copy", target: self, action: #selector(copyImage))
        let lensButton = NSButton(title: "Google Lens", target: self, action: #selector(openInLens))
        let bar = NSStackView(views: [status, copyButton, lensButton])
        bar.spacing = 8
        bar.setHuggingPriority(.defaultLow, for: .horizontal)
        bar.frame = NSRect(x: 12, y: 8, width: content.bounds.width - 24, height: 30)
        bar.autoresizingMask = [.width, .maxYMargin]
        content.addSubview(bar)
    }

    private func present() {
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
                let analyzer = ImageAnalyzer()
                let config = ImageAnalyzer.Configuration([.text, .machineReadableCode, .visualLookUp])
                let analysis = try await analyzer.analyze(image, orientation: .up, configuration: config)
                overlay.analysis = analysis
                overlay.preferredInteractionTypes = .automatic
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
    }
}
