import Cocoa
import WebKit

/// Tiny on-demand browser for Google Lens. A web view (and WebKit's helper
/// processes) exists only while the capture overlay is up with Google Lens
/// selected, or while a Lens window is open.
@MainActor
enum LensBrowser {
    private static var spare: WKWebView?

    /// Identify exactly like the Safari installed on this Mac (same WebKit), so Google
    /// sees an ordinary Safari rather than an unknown browser.
    private static var safariSuffix: String {
        let plist = URL(fileURLWithPath: "/Applications/Safari.app/Contents/Info.plist")
        let version = (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String) ?? "18.0"
        return "Version/\(version) Safari/605.1.15"
    }

    static func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()        // keeps Google's cookies (consent, robot check) between searches
        config.applicationNameForUserAgent = safariSuffix
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        return WKWebView(frame: NSRect(x: 0, y: 0, width: 440, height: 600), configuration: config)
    }

    /// Start WebKit while the overlay is open, so a search opens faster.
    static func prewarm() {
        guard spare == nil else { return }
        let webView = makeWebView()
        webView.loadHTMLString("", baseURL: nil)
        spare = webView
    }

    /// Free it again when the overlay closes without a Lens search.
    static func discardPrewarmed() {
        spare?.stopLoading()
        spare = nil
    }

    static func take() -> WKWebView {
        if let webView = spare {
            spare = nil
            return webView
        }
        return makeWebView()
    }
}

/// Shows Google Lens results as a chat: your picture and questions on the right,
/// Google's answers on the left. The real page stays behind it ("Show Page").
@MainActor
final class LensChatWindow: NSObject, NSWindowDelegate, WKNavigationDelegate {
    private static var openWindows: [LensChatWindow] = []

    static func show(image: CGImage) {
        guard let png = VisualSearch.pngData(image) else { return }
        let window = LensChatWindow(image: image, png: png)
        openWindows.append(window)
        window.start()
    }

    private struct Match: Decodable {
        let title: String
        let url: String
        let source: String
    }

    private struct Extract: Decodable {
        let overview: String?
        let loading: Bool
        let matches: [Match]
    }

    private enum Message {
        case image(NSImage, NSSize)
        case user(String)
        case loading(String)
        case google(String?, [Match])
        case note(String)
    }

    private let png: Data
    private let nsImage: NSImage
    private let imagePointSize: NSSize
    private let window: NSWindow
    private var webView: WKWebView?

    private let area = NSView()
    private let scrollView = NSScrollView()
    private let stack = NSStackView()
    private let input = NSTextField()
    private let pageButton = NSButton(title: "Show Page", target: nil, action: nil)

    private var messages: [Message] = []
    private var answerIndex: Int?             // message being filled by the current poll
    private var previousAnswer: String?       // so a follow-up doesn't re-read the old answer
    private var expectingResults = false
    private var showingPage = false
    private var pageShownForCheck = false   // showing Google's cookie or robot check

    private var pollTimer: Timer?
    private var pollCount = 0
    private var stableCount = 0
    private var lastOverview: String?

    private init(image: CGImage, png: Data) {
        self.png = png
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        imagePointSize = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        nsImage = NSImage(cgImage: image, size: imagePointSize)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 640),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "Google Lens"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 360, height: 420)
        window.delegate = self
        buildUI()
    }

    // MARK: UI

    private func buildUI() {
        guard let content = window.contentView else { return }

        pageButton.target = self
        pageButton.action = #selector(togglePage)
        let browserButton = NSButton(title: "Open in Browser", target: self, action: #selector(openInBrowser))
        let copyButton = NSButton(title: "Copy Answer", target: self, action: #selector(copyAnswer))
        for b in [pageButton, browserButton, copyButton] {
            b.bezelStyle = .recessed
            b.controlSize = .small
        }
        let topBar = NSStackView(views: [pageButton, browserButton, NSView(), copyButton])
        topBar.spacing = 6

        input.placeholderString = "Ask about this image…"
        input.target = self
        input.action = #selector(send)
        input.bezelStyle = .roundedBezel
        let sendButton = NSButton(title: "Send", target: self, action: #selector(send))
        sendButton.bezelStyle = .rounded
        let bottomBar = NSStackView(views: [input, sendButton])
        bottomBar.spacing = 8

        // The chat sits on top of the (normally hidden-behind) results page.
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(stack)
        scrollView.documentView = doc
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .windowBackgroundColor
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        area.addSubview(scrollView)

        for v in [topBar, area, bottomBar] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            topBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            topBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),

            area.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            area.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            area.trailingAnchor.constraint(equalTo: content.trailingAnchor),

            bottomBar.topAnchor.constraint(equalTo: area.bottomAnchor, constant: 10),
            bottomBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            bottomBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            bottomBar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: area.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: area.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: area.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: area.trailingAnchor),

            doc.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            doc.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            doc.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            stack.topAnchor.constraint(equalTo: doc.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor, constant: -12),
            stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -12),
        ])
    }

    private var maxBubbleWidth: CGFloat {
        max(200, (window.contentView?.bounds.width ?? 440) * 0.8)
    }

    private func render() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for message in messages {
            let row: NSView
            switch message {
            case .image(let img, let size):
                row = makeRow(imageBubble(img, size: size), fromUser: true)
            case .user(let text):
                row = makeRow(textBubble(Markdown.render(text, color: .white, linkColor: .white),
                                         fromUser: true), fromUser: true)
            case .loading(let text):
                row = makeRow(loadingBubble(text), fromUser: false)
            case .google(let overview, let matches):
                row = makeRow(textBubble(googleText(overview, matches), fromUser: false), fromUser: false)
            case .note(let text):
                row = makeRow(textBubble(NSAttributedString(string: text, attributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
                ]), fromUser: false), fromUser: false)
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        scrollToBottom()
    }

    private func scrollToBottom() {
        guard let doc = scrollView.documentView else { return }
        doc.layoutSubtreeIfNeeded()
        let y = max(0, doc.frame.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func makeRow(_ bubble: NSView, fromUser: Bool) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        bubble.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(bubble)
        NSLayoutConstraint.activate([
            bubble.topAnchor.constraint(equalTo: row.topAnchor),
            bubble.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            bubble.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor, multiplier: 0.85),
            fromUser ? bubble.trailingAnchor.constraint(equalTo: row.trailingAnchor)
                     : bubble.leadingAnchor.constraint(equalTo: row.leadingAnchor),
        ])
        return row
    }

    private func bubbleBackground(fromUser: Bool, inset: CGFloat, content: NSView) -> NSView {
        let bg = NSView()
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 14
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            bg.layer?.backgroundColor = fromUser
                ? NSColor.controlAccentColor.cgColor
                : NSColor.secondaryLabelColor.withAlphaComponent(0.14).cgColor
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: bg.topAnchor, constant: inset),
            content.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -inset),
            content.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: inset + 4),
            content.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -inset - 4),
        ])
        return bg
    }

    private func textBubble(_ text: NSAttributedString, fromUser: Bool) -> NSView {
        let label = NSTextField(wrappingLabelWithString: "")
        label.attributedStringValue = text
        label.isSelectable = true
        label.allowsEditingTextAttributes = true     // makes links clickable
        label.preferredMaxLayoutWidth = maxBubbleWidth - 32
        return bubbleBackground(fromUser: fromUser, inset: 8, content: label)
    }

    private func imageBubble(_ image: NSImage, size: NSSize) -> NSView {
        var w = min(maxBubbleWidth - 12, size.width)
        var h = w * size.height / max(size.width, 1)
        if h > 260 { h = 260; w = h * size.width / max(size.height, 1) }
        let view = NSImageView(image: image)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.wantsLayer = true
        view.layer?.cornerRadius = 10
        view.layer?.masksToBounds = true
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: w),
            view.heightAnchor.constraint(equalToConstant: h),
        ])
        return bubbleBackground(fromUser: true, inset: 4, content: view)
    }

    private func loadingBubble(_ text: String) -> NSView {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        let row = NSStackView(views: [spinner, label])
        row.spacing = 6
        return bubbleBackground(fromUser: false, inset: 8, content: row)
    }

    private func googleText(_ overview: String?, _ matches: [Match]) -> NSAttributedString {
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
        let bold: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]
        let out = NSMutableAttributedString()
        if let overview, !overview.isEmpty {
            out.append(Markdown.render(overview))
        } else {
            out.append(NSAttributedString(string: "Here's what Google Lens found:", attributes: body))
        }
        if !matches.isEmpty {
            out.append(NSAttributedString(string: "\n\nResults\n", attributes: bold))
            for (i, m) in matches.enumerated() {
                var link = body
                if let url = URL(string: m.url) { link[.link] = url }
                out.append(NSAttributedString(string: "• ", attributes: body))
                out.append(NSAttributedString(string: m.title, attributes: link))
                out.append(NSAttributedString(string: "  \(m.source)" + (i < matches.count - 1 ? "\n" : ""),
                                              attributes: [.font: NSFont.systemFont(ofSize: 11),
                                                           .foregroundColor: NSColor.tertiaryLabelColor]))
            }
        }
        return out
    }

    private func setAnswer(_ message: Message) {
        if let i = answerIndex, i < messages.count {
            messages[i] = message
        } else {
            messages.append(message)
            answerIndex = messages.count - 1
        }
        render()
    }

    // MARK: Flow

    private func start() {
        NSApp.activate()
        window.center()
        window.makeKeyAndOrderFront(nil)

        messages = [.image(nsImage, imagePointSize), .loading("Asking Google Lens…")]
        answerIndex = 1
        render()

        let webView = LensBrowser.take()
        webView.navigationDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        area.addSubview(webView, positioned: .below, relativeTo: scrollView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: area.topAnchor),
            webView.bottomAnchor.constraint(equalTo: area.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: area.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: area.trailingAnchor),
        ])
        self.webView = webView

        // Upload the image to Lens from this web view (results belong to its session).
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        var request = URLRequest(url: URL(string: "https://lens.google.com/v3/upload?hl=en&st=\(ms)")!)
        let boundary = "macscr-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"encoded_image\"; filename=\"screenshot.png\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/png\r\n\r\n".data(using: .utf8)!)
        body.append(png)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        expectingResults = true
        webView.load(request)
    }

    @objc private func send() {
        let question = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, let webView, webView.url != nil else { return }
        input.stringValue = ""
        if showingPage { setShowingPage(false) }

        previousAnswer = lastOverview
        messages.append(.user(question))
        messages.append(.loading("Thinking…"))
        answerIndex = messages.count - 1
        render()
        expectingResults = true

        // Type the question into the page's own search box; otherwise add it to the URL.
        let quoted = (try? String(data: JSONEncoder().encode(question), encoding: .utf8)) ?? "\"\""
        webView.evaluateJavaScript(Self.askJS + "(\(quoted))") { [weak self] result, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if (result as? Bool) == true {
                    // The page may update without a full navigation, so start reading soon.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        MainActor.assumeIsolated {
                            if self?.pollTimer == nil { self?.startPolling() }
                        }
                    }
                } else {
                    self.askViaURL(question)
                }
            }
        }
    }

    private func askViaURL(_ question: String) {
        guard let webView, let current = webView.url,
              var comps = URLComponents(url: current, resolvingAgainstBaseURL: false) else { return }
        var items = comps.queryItems ?? []
        items.removeAll { $0.name == "q" || $0.name == "start" }
        items.append(URLQueryItem(name: "q", value: question))
        comps.queryItems = items
        if let url = comps.url { webView.load(URLRequest(url: url)) }
    }

    // MARK: Reading the results

    private func startPolling() {
        pollTimer?.invalidate()
        pollCount = 0
        stableCount = 0
        lastOverview = nil
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        expectingResults = false
    }

    private func poll() {
        guard let webView else { return }
        pollCount += 1
        webView.evaluateJavaScript(Self.extractJS) { [weak self] result, _ in
            MainActor.assumeIsolated { self?.handle(result as? String) }
        }
    }

    private func handle(_ json: String?) {
        guard pollTimer != nil else { return }
        let extract = json.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(Extract.self, from: $0) }

        if let extract, let overview = extract.overview, !overview.isEmpty, overview != previousAnswer {
            setAnswer(.google(overview, extract.matches))      // updates live as Google writes
            if !extract.loading && overview == lastOverview { stableCount += 1 } else { stableCount = 0 }
            lastOverview = overview
            if stableCount >= 2 { stopPolling() }
        } else if let extract, pollCount >= 10, !extract.matches.isEmpty {
            setAnswer(.google(nil, extract.matches))           // no AI overview, show the results
            lastOverview = nil
            stopPolling()
        } else if pollCount >= 30 {
            setAnswer(.note("Google didn't return an answer macscr can read. Click Show Page to see the full results."))
            stopPolling()
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url else { return }
        let host = url.host ?? ""
        if host.contains("consent.") {
            showCheck("Google wants you to accept or reject cookies first (only once). Choose on the page and the answer will appear here.")
            return
        }
        if host.contains("google.") && url.path.hasPrefix("/sorry") {
            showCheck("Google wants to check that you're not a robot. Tick the box on the page (and finish the check if it asks); the answer will appear here. macscr keeps the result, so this shouldn't come up often.")
            return
        }
        guard expectingResults, url.path.contains("/search") else { return }
        if pageShownForCheck {
            pageShownForCheck = false
            setShowingPage(false)
            setAnswer(.loading("Asking Google Lens…"))
        }
        startPolling()
    }

    /// Shows Google's own page so you can deal with it; the chat comes back afterwards.
    private func showCheck(_ note: String) {
        pollTimer?.invalidate()
        pollTimer = nil
        expectingResults = true
        pageShownForCheck = true
        setAnswer(.note(note))
        setShowingPage(true)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    private func loadFailed(_ error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        stopPolling()
        setAnswer(.note("Couldn't reach Google Lens: \(error.localizedDescription)"))
    }

    // MARK: Buttons

    @objc private func togglePage() {
        setShowingPage(!showingPage)
    }

    private func setShowingPage(_ show: Bool) {
        showingPage = show
        scrollView.isHidden = show
        pageButton.title = show ? "Show Chat" : "Show Page"
    }

    @objc private func openInBrowser() {
        GoogleLens.openInBrowser(png)
    }

    @objc private func copyAnswer() {
        let text = messages.compactMap { m -> String? in
            if case .google(let o, _) = m { return o }
            return nil
        }.last ?? nil
        guard let text, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func windowWillClose(_ notification: Notification) {
        // Shut the browser down completely.
        stopPolling()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        LensChatWindow.openWindows.removeAll { $0 === self }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        render()
    }

    // MARK: Page scripts

    /// Finds Google's AI Overview on the page and converts it to Markdown
    /// (headings, lists, bold/italic, code, links), plus a few result links.
    private static let extractJS = #"""
    (() => {
      const norm = s => (s || "").replace(/[ \t]+\n/g, "\n").replace(/\n[ \t]+/g, "\n").replace(/\n{3,}/g, "\n\n").trim();
      const cleanHref = h => {
        try {
          const u = new URL(h, location.href);
          if (/(^|\.)google\./.test(u.hostname) && u.pathname === "/url") return u.searchParams.get("q") || u.searchParams.get("url");
          return u.href;
        } catch (e) { return null; }
      };
      const BLOCK = /^(block|flex|grid|list-item|table|flow-root)$/;
      const wrap = (s, m) => s.trim() ? s.replace(/^(\s*)([\s\S]*?)(\s*)$/, "$1" + m + "$2" + m + "$3") : s;
      const toMD = (n, parentWeight) => {
        if (n.nodeType === 3) return n.nodeValue.replace(/\s+/g, " ");
        if (n.nodeType !== 1) return "";
        const tag = n.tagName.toLowerCase();
        if (/^(script|style|svg|img|noscript|button|textarea|input|video|canvas)$/.test(tag)) return "";
        const cs = getComputedStyle(n);
        if (cs.display === "none" || cs.visibility === "hidden") return "";
        if (n.getAttribute("role") === "button" && !n.querySelector("a[href]")) return "";
        const weight = parseInt(cs.fontWeight) || 400;
        const kids = () => [...n.childNodes].map(c => toMD(c, weight)).join("");
        if (tag === "br") return "\n";
        if (tag === "pre") return "\n```\n" + (n.innerText || "").replace(/\n+$/, "") + "\n```\n";
        if (tag === "code") return "`" + (n.textContent || "").trim() + "`";
        if (tag === "a") {
          const t = kids().replace(/\s+/g, " ").trim();
          const h = cleanHref(n.getAttribute("href") || "");
          if (!t) return "";
          if (!h || !/^https?:/.test(h)) return t;
          return " [" + t.replace(/[\[\]]/g, "") + "](" + h.replace(/\(/g, "%28").replace(/\)/g, "%29") + ") ";
        }
        if (/^h[1-6]$/.test(tag) || n.getAttribute("role") === "heading") {
          const t = kids().replace(/\s+/g, " ").replace(/\*\*/g, "").trim();
          return t ? "\n\n### " + t + "\n\n" : "";
        }
        let inner = kids();
        const inlineBold = !BLOCK.test(cs.display) && weight >= 600 && parentWeight < 600;
        if (tag === "strong" || tag === "b" || inlineBold) inner = wrap(inner, "**");
        if (tag === "em" || tag === "i") inner = wrap(inner, "*");
        if (cs.display === "list-item" || tag === "li") {
          const p = n.parentElement;
          const ol = p && p.tagName === "OL";
          const depth = (() => { let d = 0, e = p; while (e) { if (e.tagName === "UL" || e.tagName === "OL") d++; e = e.parentElement; } return Math.max(d - 1, 0); })();
          const bullet = ol ? ([...p.children].indexOf(n) + 1) + ". " : "- ";
          return "\n" + "  ".repeat(depth) + bullet + inner.replace(/\n+/g, " ").trim() + "\n";
        }
        if (BLOCK.test(cs.display) || tag === "p" || tag === "ul" || tag === "ol") return "\n" + inner + "\n";
        return inner;
      };

      let overview = null, loading = false;
      const heads = [...document.querySelectorAll("div, span, h1, h2, h3, strong")]
        .filter(e => e.childElementCount <= 1 && /^AI Overview$/i.test((e.textContent || "").trim()));
      if (heads.length) {
        let el = heads[0];
        for (let i = 0; i < 10 && el.parentElement; i++) {
          el = el.parentElement;
          if ((el.innerText || "").length > 300) break;
        }
        if (!window.__macscrMore) {
          const more = [...el.querySelectorAll('[role="button"], button')]
            .find(b => /^(Show more|Show all)$/i.test((b.innerText || "").trim()));
          if (more) { more.click(); window.__macscrMore = true; }
        }
        let t = norm(toMD(el, 400));
        t = t.replace(/^\s*(### )?AI Overview\s*/i, "");
        const cut = t.search(/AI responses may include mistakes|\n\s*Show more\s*$|Dive deeper in AI Mode/i);
        if (cut > 0) t = t.slice(0, cut);
        overview = norm(t.replace(/ +([.,;:!?])/g, "$1").replace(/ {2,}/g, " "));
        loading = overview.length < 40 || /^(Generating|Searching|Thinking)/i.test(overview);
      }
      const seen = new Set(), matches = [];
      for (const a of document.querySelectorAll('a[href^="http"]')) {
        let host;
        try { host = new URL(a.href).hostname; } catch (e) { continue; }
        if (/(^|\.)google\.|gstatic\.|googleusercontent\./.test(host)) continue;
        const lines = norm(a.innerText || a.getAttribute("aria-label")).split("\n").filter(Boolean);
        if (!lines.length) continue;
        const title = lines.sort((x, y) => y.length - x.length)[0];
        if (title.length < 4 || seen.has(a.href)) continue;
        seen.add(a.href);
        matches.push({ title: title.slice(0, 120), url: a.href, source: host.replace(/^www\./, "") });
        if (matches.length >= 6) break;
      }
      return JSON.stringify({ overview, loading, matches });
    })()
    """#

    /// Types a follow-up into the page's search box and submits it. Returns false if there's no box.
    private static let askJS = #"""
    (q => {
      const field = document.querySelector('textarea[name="q"], input[name="q"]');
      if (!field) return false;
      field.focus();
      const proto = Object.getPrototypeOf(field);
      const setter = Object.getOwnPropertyDescriptor(proto, "value").set;
      setter.call(field, q);
      field.dispatchEvent(new Event("input", { bubbles: true }));
      if (field.form) {
        if (field.form.requestSubmit) field.form.requestSubmit(); else field.form.submit();
      } else {
        field.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", code: "Enter", keyCode: 13, bubbles: true }));
      }
      return true;
    })
    """#
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
