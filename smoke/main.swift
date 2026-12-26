import Cocoa
import ScreenCaptureKit
import WebKit
let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
setvbuf(stdout, nil, _IONBF, 0)
func shot(_ name: String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-C", "-t", "jpg", out.appendingPathComponent(name + ".jpg").path]
    try? p.run(); p.waitUntilExit()
}
func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
let src = CGEventSource(stateID: .hidSystemState)
@MainActor func mouse(_ t: CGEventType, _ x: CGFloat, _ y: CGFloat) async {
    let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: t == .rightMouseDown || t == .rightMouseUp ? .right : .left)!
    e.post(tap: .cghidEventTap)       // flags come from the keys that are down
    await nap(0.03)
}
@MainActor func key(_ code: CGKeyCode, _ down: Bool) async {
    CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)!.post(tap: .cghidEventTap)
    await nap(0.08)
}
var cap: CaptureController?
@MainActor func state(_ l: String) {
    var s = "none"
    if let c = cap {
        s = Mirror(reflecting: c).children.filter { ["selection", "drag", "currentFlags", "recordKeyDown", "commandHeld"].contains($0.label ?? "") }
            .map { "\($0.label!)=\($0.value)" }.joined(separator: " ")
    }
    print("STATE", l, "active", NSApp.isActive, "hw", NSEvent.modifierFlags.rawValue, s)
}
// The windows to click live in a process of their own, like another app's.
var keep: [NSWindow] = []
@MainActor func showWindows() {
    let H = NSScreen.screens[0].frame.height
    print("STATE screen", NSScreen.screens[0].frame, NSScreen.screens[0].backingScaleFactor)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("page"); try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let pics = ((try? FileManager.default.subpathsOfDirectory(atPath: "/System/Library/Desktop Pictures")) ?? []).filter { $0.hasSuffix(".heic") || $0.hasSuffix(".jpg") }.sorted()
    print("STATE pics", pics.prefix(4))
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    p.arguments = ["-s", "format", "jpeg", "-Z", "640", "/System/Library/Desktop Pictures/" + (pics.first ?? ""), "--out", dir.appendingPathComponent("p.jpg").path]
    p.standardOutput = FileHandle.nullDevice; try? p.run(); p.waitUntilExit()
    let html = """
    <body style="margin:0;font:14px -apple-system;background:#fff;color:#222"><div style="background:#f2f2f4;padding:10px 20px;border-bottom:1px solid #ddd">News &nbsp; Sport &nbsp; Weather</div>
    <div style="padding:20px;width:640px"><h2 style="margin:0 0 8px">A page with a photo</h2><p>Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam.</p>
    <div style="display:flex;gap:20px"><img id=a src="p.jpg" style="width:300px;height:190px;object-fit:cover"><img src="p.jpg" style="width:200px;height:190px;object-fit:cover;border-radius:12px"></div>
    <div style="display:flex;gap:16px;margin-top:20px"><div style="width:180px;height:110px;border-radius:10px;box-shadow:0 2px 10px #0003;padding:12px">Card with shadow<br><small>Some text in it</small></div>
    <div style="width:180px;height:110px;border-radius:10px;border:1px solid #ddd;padding:12px">Card with border</div><div style="width:160px;height:134px;background:#000"></div></div></div></body>
    """
    try? html.write(to: dir.appendingPathComponent("i.html"), atomically: true, encoding: .utf8)
    let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 700, height: 520))
    let w = NSWindow(contentRect: NSRect(x: 40, y: H - 600, width: 700, height: 520), styleMask: [.titled, .closable], backing: .buffered, defer: false)
    w.title = "Page"; w.contentView = web; w.orderFrontRegardless()
    web.loadFileURL(dir.appendingPathComponent("i.html"), allowingReadAccessTo: dir)
    let w2 = NSWindow(contentRect: NSRect(x: 780, y: H - 400, width: 200, height: 160), styleMask: [.titled], backing: .buffered, defer: false)
    w2.title = "Small"; w2.orderFrontRegardless()
    keep = [w, w2]
    // Big windows behind, so Mission Control has to shrink things.
    let size = NSScreen.screens[0].visibleFrame.size
    for i in 1...5 {
        let o = NSWindow(contentRect: NSRect(x: 60 + CGFloat(i) * 30, y: 80 + CGFloat(i) * 10, width: size.width * 0.75, height: size.height * 0.75),
                         styleMask: [.titled], backing: .buffered, defer: false)
        o.title = "Big \(i)"; o.orderFrontRegardless(); o.order(.below, relativeTo: w.windowNumber); keep.append(o)
    }
}

@MainActor func run() async {
    AppDefaults.store = UserDefaults(suiteName: "smoke3")!
    Settings.registerDefaults()
    Settings.saveFolder = FileManager.default.temporaryDirectory
    let hk = HotKeyManager()
    hk.onTrigger = { MainLoop.run {
        if let c = cap { c.cancel(); return }
        let c = CaptureController(); cap = c; c.onFinish = { cap = nil }
        c.start()
    } }
    print("STATE register", hk.register(.defaultCapture))
    let H = NSScreen.screens[0].frame.height, scale = NSScreen.screens[0].backingScaleFactor
    print("STATE screen", NSScreen.screens[0].frame, scale)
    let helper = Process(); helper.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); helper.arguments = [out.path, "windows"]; try? helper.run()
    await nap(6)
    func open(_ wait: Double) async {
        await key(55, true); await key(56, true); await key(1, true); await key(1, false); await key(55, false); await key(56, false)
        await nap(wait)
    }
    func areas() -> [SnapSuggestions.Area] {
        guard let c = cap, let s = Mirror(reflecting: c).children.first(where: { $0.label == "suggestions" })?.value as? [Int: [SnapSuggestions.Area]] else { return [] }
        return s[0] ?? []
    }
    func dump(_ l: String) {
        for i in (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [] {
            let r = CGRect(dictionaryRepresentation: i[kCGWindowBounds as String] as! NSDictionary)!
            print("STATE", l, "cg", i[kCGWindowNumber as String]!, i[kCGWindowOwnerName as String] ?? "", "layer", i[kCGWindowLayer as String]!, "a", i[kCGWindowAlpha as String]!, Int(r.minX), Int(r.minY), Int(r.width), Int(r.height))
        }
    }
    func clip() -> String { guard let d = NSPasteboard.general.data(forType: .png), let r = NSBitmapImageRep(data: d) else { return "none" }; return "\(r.pixelsWide)x\(r.pixelsHigh)" }
    func expected(_ a: SnapSuggestions.Area?) -> String { a.map { "\(Int($0.frame.width * scale))x\(Int($0.frame.height * scale))" } ?? "none" }
    func click(_ x: CGFloat, _ y: CGFloat) async { await mouse(.mouseMoved, x, y); await mouse(.leftMouseDown, x, y); await mouse(.leftMouseUp, x, y) }
    func mission() async { let mc = Process(); mc.executableURL = URL(fileURLWithPath: "/usr/bin/open"); mc.arguments = ["-a", "Mission Control"]; try? mc.run(); mc.waitUntilExit(); await nap(3) }
    await open(3); cap?.cancel(); await nap(0.7)
    func cases(_ l: String) async {
        for (name, x, y) in [("page window", CGFloat(720), CGFloat(120)), ("small window", 880, 300), ("photo", 210, 310), ("right edge", NSScreen.screens[0].frame.width - 40, H - 160)] {
            await open(3)
            let want = expected(SnapSuggestions.suggestion(at: NSPoint(x: x, y: H - y), in: areas()))
            NSPasteboard.general.clearContents(); await click(x, y); await nap(1.5)
            print("STATE", l, name, "click -> clip", clip(), "want", want, "overlay", cap != nil); cap?.cancel(); await nap(0.7)
        }
        await open(3); NSPasteboard.general.clearContents()
        for n in 1...2 { for t in [CGEventType.leftMouseDown, .leftMouseUp] { let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: CGPoint(x: NSScreen.screens[0].frame.width - 3, y: 200), mouseButton: .left)!; e.setIntegerValueField(.mouseEventClickState, value: Int64(n)); e.post(tap: .cghidEventTap); await nap(0.05) } }
        await nap(1.5); print("STATE", l, "double-click at the edge -> clip", clip()); cap?.cancel(); await nap(0.7)
        await mission(); dump(l + " mc"); await open(3)
        print("STATE", l, "mc areas", areas().count, "windows", areas().filter { $0.window != nil }.count)
        for a in areas() where a.window != nil { print("STATE", l, "mc area", a.window!, Int(a.frame.minX), Int(H - a.frame.maxY), Int(a.frame.width), Int(a.frame.height)) }
        shot(l + "_mc")
        if let t = areas().filter({ $0.window != nil }).max(by: { $0.frame.width < $1.frame.width }) {
            NSPasteboard.general.clearContents(); await click(t.frame.midX, H - t.frame.midY); await nap(3)
            let real = real[t.window!]
            print("STATE", l, "mc thumbnail", Int(t.frame.width), Int(t.frame.height), "click -> clip", clip(), "want", real.map { "\(Int($0.width * scale))x\(Int($0.height * scale))" } ?? "?")
        }
        cap?.cancel(); await nap(1); if SnapSuggestions.windowsOnScreen().missionControl { await mission() }
        await nap(1)
    }
    dump("normal")
    var real: [CGWindowID: NSRect] = [:]
    for w in SnapSuggestions.windowsOnScreen().windows { real[w.id] = w.frame }
    await cases("plain")
    // Like a window or trackpad tool: takes each click and passes a copy on.
    Thread.detachNewThread {
        let mask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue) | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, _, e, _ in
            if e.getIntegerValueField(.eventSourceUserData) == 4242 { return Unmanaged.passUnretained(e) }
            let copy = e.copy()!; copy.setIntegerValueField(.eventSourceUserData, value: 4242); copy.post(tap: .cgSessionEventTap); return nil
        }, userInfo: nil) else { print("STATE no tap"); return }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true); CFRunLoopRun()
    }
    await nap(1)
    await cases("with-tool")
    helper.terminate()
    exit(0)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
DispatchQueue.main.async { Task { @MainActor in if CommandLine.arguments.count > 2 { showWindows() } else { await run() } } }
DispatchQueue.main.asyncAfter(deadline: .now() + 400) { print("TIMEOUT"); exit(2) }
app.run()
