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

    private static func save(_ data: Data) {
        let folder = Settings.saveFolder
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            let base = "Screenshot \(formatter.string(from: Date()))"
            var url = folder.appendingPathComponent("\(base).png")
            var n = 2
            while fm.fileExists(atPath: url.path) {
                url = folder.appendingPathComponent("\(base) (\(n)).png")
                n += 1
            }
            try data.write(to: url)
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
