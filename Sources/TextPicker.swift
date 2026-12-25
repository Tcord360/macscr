import Cocoa
import VisionKit

/// Live Text on the frozen screens, like in Photos: all text is highlighted and you select
/// the words you want. Everything is read on this Mac.
@MainActor
final class TextPicker {
    enum State { case reading, ready, noText, unavailable }

    private struct Screen {
        let image: CGImage
        let overlay: ImageAnalysisOverlayView
    }

    private(set) var state = State.reading
    var onStateChange: (() -> Void)?
    private var screens: [Screen] = []
    private var clipboardCount = 0

    /// Starts reading. `screens`: each frozen picture and the view that shows it.
    init(screens: [(image: CGImage, view: NSView)]) {
        guard ImageAnalyzer.isSupported else {
            state = .unavailable
            return
        }
        self.screens = screens.map { image, view in
            let overlay = ImageAnalysisOverlayView(frame: view.bounds)
            overlay.autoresizingMask = [.width, .height]
            overlay.isSupplementaryInterfaceHidden = true       // no Live Text button in the corner
            overlay.isHidden = true
            view.addSubview(overlay)
            return Screen(image: image, overlay: overlay)
        }
        Task { await read() }
    }

    private func read() async {
        let analyzer = ImageAnalyzer()
        let configuration = ImageAnalyzer.Configuration([.text])
        var found = false
        var failed = false
        for screen in screens {
            do {
                let analysis = try await analyzer.analyze(screen.image, orientation: .up, configuration: configuration)
                guard analysis.hasResults(for: .text) else { continue }
                screen.overlay.analysis = analysis
                screen.overlay.preferredInteractionTypes = .textSelection
                screen.overlay.selectableItemsHighlighted = true
                found = true
                state = .ready
                onStateChange?()
            } catch {
                failed = true
            }
        }
        if !found {
            state = failed ? .unavailable : .noText
            onStateChange?()
        }
    }

    func show(in window: NSWindow) {
        clipboardCount = NSPasteboard.general.changeCount
        for s in screens {
            s.overlay.isHidden = false
            if s.overlay.window === window { window.makeFirstResponder(s.overlay) }
        }
    }

    func hide() {
        for s in screens {
            s.overlay.resetSelection()
            s.overlay.isHidden = true
        }
    }

    /// Copies the selected words. False if nothing is selected.
    func copySelection() -> Bool {
        let text = screens.map(\.overlay).filter(\.hasActiveTextSelection).map(\.selectedText)
            .joined(separator: "\n")
        guard !text.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        return true
    }

    /// What was copied since text selection was shown (also with the right-click menu).
    var copiedText: String? {
        guard NSPasteboard.general.changeCount != clipboardCount else { return nil }
        return NSPasteboard.general.string(forType: .string)
    }

    // MARK: Confirmation

    private static var pill: RecordingPill?

    /// Briefly shows what was copied.
    static func confirm(_ text: String, on screen: NSScreen) {
        self.pill?.close()
        let pill = RecordingPill(screen: screen)
        self.pill = pill
        pill.onClick = { [weak pill] in pill?.close() }
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        pill.show("Copied: " + (line.count > 50 ? line.prefix(50).trimmingCharacters(in: .whitespaces) + "…" : line), dot: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            MainActor.assumeIsolated {
                pill.close()
                if self.pill === pill { self.pill = nil }
            }
        }
    }
}
