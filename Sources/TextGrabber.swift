import Cocoa
import Vision

/// ⌥ + select: reads the text in the selection (on this Mac, with Apple's Vision) and
/// copies it, then briefly shows what was copied.
@MainActor
enum TextGrabber {
    private static var pill: RecordingPill?

    static func copyText(from image: CGImage, on screen: NSScreen) {
        pill?.close()
        let pill = RecordingPill(screen: screen)
        self.pill = pill
        pill.show("Reading text…", dot: false)

        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try recognize(image) } }.value
            switch result {
            case .success(let text) where !text.isEmpty:
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                pill.show("Copied: \(preview(text))", dot: false)
            case .success:
                pill.show("No text found", dot: false)
            case .failure(let error):
                pill.show("Couldn't read the text: \(error.localizedDescription)", dot: false)
            }
            pill.onClick = { [weak pill] in pill?.close() }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            pill.close()
            if self.pill === pill { self.pill = nil }
        }
    }

    private static func preview(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 50 ? line.prefix(50).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    nonisolated static func recognize(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        // Your own languages first, as far as macOS can read them.
        let supported = (try? request.supportedRecognitionLanguages()) ?? []
        var languages: [String] = []
        for wanted in Locale.preferredLanguages + ["en-US"] {
            let base = wanted.prefix { $0 != "-" }
            if let match = supported.first(where: { $0 == wanted })
                ?? supported.first(where: { $0.prefix { $0 != "-" } == base }),
               !languages.contains(match) { languages.append(match) }
        }
        if !languages.isEmpty { request.recognitionLanguages = languages }

        try VNImageRequestHandler(cgImage: image).perform([request])
        let pieces = (request.results ?? []).compactMap { r in
            r.topCandidates(1).first.map { (text: $0.string, box: r.boundingBox) }
        }

        // Vision lists the text in reading order. Pieces next to each other on one line stay on one line.
        var text = ""
        var previous: CGRect?
        for piece in pieces {
            if let p = previous {
                let overlap = min(p.maxY, piece.box.maxY) - max(p.minY, piece.box.minY)
                let sameLine = overlap > min(p.height, piece.box.height) * 0.5 && piece.box.minX >= p.maxX - 0.01
                text += sameLine ? " " : "\n"
            }
            text += piece.text
            previous = piece.box
        }
        return text
    }
}
