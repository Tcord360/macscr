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
    w.orderOut(nil)
    func send(_ type: CGEventType, dx: Int64 = 0, dy: Int64 = 0, clicks: Int64 = 1, flags: CGEventFlags) async {
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: 400, y: 300), mouseButton: .left)!
        e.setIntegerValueField(.mouseEventDeltaX, value: dx)
        e.setIntegerValueField(.mouseEventDeltaY, value: dy)
        e.setIntegerValueField(.mouseEventClickState, value: clicks)
        e.flags = flags
        NSApp.postEvent(NSEvent(cgEvent: e)!, atStart: false)
        try? await Task.sleep(nanoseconds: 60_000_000)
    }
    func flags(_ f: CGEventFlags) async {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: true)!
        e.type = .flagsChanged
        e.flags = f
        NSApp.postEvent(NSEvent(cgEvent: e)!, atStart: false)
        try? await Task.sleep(nanoseconds: 60_000_000)
    }
    func shot(_ name: String) {
        if let i = CGWindowListCreateImage(.infinite, .optionOnScreenOnly, kCGNullWindowID, []) { png(i, name) }
    }
    func result(_ name: String) async {
        print(name, "busy", ScreenRecorder.shared.isBusy)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        shot("during-\(name).png")
        await ScreenRecorder.shared.stopAndWait()
        guard let s = NSPasteboard.general.string(forType: .fileURL), let url = URL(string: s) else { print(name, "no file"); return }
        let asset = AVURLAsset(url: url)
        let size = try? await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize)
        print(name, "size", size as Any, "duration", (try? await asset.load(.duration).seconds) as Any)
        let gen = AVAssetImageGenerator(asset: asset)
        if let r = try? await gen.image(at: CMTime(seconds: 1, preferredTimescale: 600)) { png(r.image, "frame-\(name).png") }
        shot("saved-\(name).png")
        NSPasteboard.general.clearContents()
    }
    for name in ["area", "full", "plain"] {
        let f: CGEventFlags = name == "plain" ? [] : .maskShift
        let c = CaptureController()
        c.onFinish = { print(name, "overlay finished") }
        await c.start()
        try? await Task.sleep(nanoseconds: 400_000_000)
        await flags(f)
        await send(.leftMouseDown, flags: f)
        if name == "full" {
            await send(.leftMouseUp, flags: f)
            await send(.leftMouseDown, clicks: 2, flags: f)
        } else {
            await send(.leftMouseDragged, dx: 200, dy: 120, flags: f)
            if name == "area" { shot("overlay-\(name).png") }
            await send(.leftMouseUp, flags: f)
        }
        if name == "plain" {
            print("plain busy", ScreenRecorder.shared.isBusy, "png", NSPasteboard.general.data(forType: .png)?.count ?? 0)
        } else { await result(name) }
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
DispatchQueue.main.async { Task { @MainActor in await run() } }
DispatchQueue.main.asyncAfter(deadline: .now() + 60) { print("TIMEOUT"); exit(2) }
app.run()
