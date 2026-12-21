import AVFoundation
import Cocoa

let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
setvbuf(stdout, nil, _IONBF, 0)

func png(_ image: CGImage, _ name: String) {
    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent(name))
}

@MainActor func run() async {
    AppDefaults.store = UserDefaults(suiteName: "smoke")!
    Settings.registerDefaults()
    Settings.saveFolder = out
    print("permission", ScreenPermission.isGranted, "screens", NSScreen.screens.map { "\($0.frame) @\($0.backingScaleFactor)" })

    let vc = SettingsViewController(embedded: false)
    let w = NSWindow(contentViewController: vc)
    w.orderFrontRegardless()
    vc.view.layoutSubtreeIfNeeded()
    print("settings size", vc.view.frame.size)
    let rep = vc.view.bitmapImageRepForCachingDisplay(in: vc.view.bounds)!
    vc.view.cacheDisplay(in: vc.view.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("settings.png"))
    let screen = NSScreen.screens[0]
    for (name, rect) in [("area", NSRect(x: 101, y: 203, width: 333, height: 217)),
                         ("tiny", NSRect(x: 0, y: 0, width: 5, height: 5)),
                         ("full", NSRect(origin: .zero, size: screen.frame.size))] {
        ScreenRecorder.shared.start(screen: screen, rect: rect)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        if let shot = CGWindowListCreateImage(.infinite, .optionOnScreenOnly, kCGNullWindowID, []) { png(shot, "during-\(name).png") }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        await ScreenRecorder.shared.stopAndWait()
        print(name, "clipboard:", NSPasteboard.general.string(forType: .fileURL) ?? "none")
        guard let s = NSPasteboard.general.string(forType: .fileURL), let url = URL(string: s) else { continue }
        let asset = AVURLAsset(url: url)
        let track = try? await asset.loadTracks(withMediaType: .video).first
        let size = try? await track?.load(.naturalSize)
        let dur = try? await asset.load(.duration).seconds
        print(name, url.lastPathComponent, "size", size as Any, "duration", dur as Any)
        let gen = AVAssetImageGenerator(asset: asset)
        if let r = try? await gen.image(at: CMTime(seconds: 1, preferredTimescale: 600)) { png(r.image, "frame-\(name).png") }
        NSPasteboard.general.clearContents()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
DispatchQueue.main.async { Task { @MainActor in await run() } }
DispatchQueue.main.asyncAfter(deadline: .now() + 60) { print("TIMEOUT"); exit(2) }
app.run()
