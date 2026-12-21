import Cocoa

enum Output {
    /// Copies to the clipboard and/or saves a PNG, depending on Settings.
    static func deliver(_ image: CGImage, scale: CGFloat) {
        let rep = NSBitmapImageRep(cgImage: image)
        // Keep Retina screenshots at their on-screen size when pasted (144 dpi).
        rep.size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }

        if Settings.copyToClipboard {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setData(png, forType: .png)
            if let tiff = rep.tiffRepresentation {
                pasteboard.setData(tiff, forType: .tiff)
            }
        }

        if Settings.saveToFolder {
            save(png)
        }
    }

    /// Moves a finished recording to the save folder (always: a video has to live somewhere)
    /// and copies the file to the clipboard if copying is on.
    static func deliverRecording(_ temp: URL) throws -> URL {
        let url = try newFileURL(prefix: "Recording", ext: "mp4")
        try FileManager.default.moveItem(at: temp, to: url)
        if Settings.copyToClipboard {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([url as NSURL])
        }
        return url
    }

    /// An unused, dated file name in the save folder (created if needed).
    private static func newFileURL(prefix: String, ext: String) throws -> URL {
        let folder = Settings.saveFolder
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "\(prefix) \(formatter.string(from: Date()))"
        var url = folder.appendingPathComponent("\(base).\(ext)")
        var n = 2
        while fm.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) (\(n)).\(ext)")
            n += 1
        }
        return url
    }

    private static func save(_ data: Data) {
        do {
            try data.write(to: newFileURL(prefix: "Screenshot", ext: "png"))
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't save the screenshot"
            alert.informativeText = (Settings.copyToClipboard ? "It's still on your clipboard.\n\n" : "")
                + error.localizedDescription
            NSApp.activate()
            alert.runModal()
        }
    }
}
