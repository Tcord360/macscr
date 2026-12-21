import AVFoundation
import Cocoa
import ScreenCaptureKit

/// Records an area of a screen (or all of it) to an .mp4 file.
///
/// While recording, a small pill at the top of the screen shows the time and stops the
/// recording when clicked; the capture shortcut stops it too. An outline marks the
/// recorded area. Neither shows up in the video.
@MainActor
final class ScreenRecorder {
    static let shared = ScreenRecorder()

    private enum State { case idle, starting, recording, stopping }
    private var state = State.idle
    private var stopRequested = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    private var stream: SCStream?
    private var writer: RecordingWriter?
    private var tempURL: URL?
    private var outline: NSWindow?
    private var pill: RecordingPill?
    private var timer: Timer?
    private var startedAt = Date()

    /// True from the moment a recording is starting until its file is saved.
    var isBusy: Bool { state != .idle }

    // MARK: Start / stop

    /// - Parameter rect: the area in points, relative to the screen's bottom-left corner.
    func start(screen: NSScreen, rect: NSRect) {
        guard state == .idle, let displayID = screen.displayID else { return }
        state = .starting
        stopRequested = false

        let scale = screen.backingScaleFactor
        let area = RecordingArea(rect: rect, screenSize: screen.frame.size, scale: scale)
        if !area.isWholeScreen { outline = Self.makeOutline(around: area.cocoaRect, on: screen) }
        pill?.close()
        let pill = RecordingPill(screen: screen)
        pill.onClick = { [weak self] in self?.stop() }
        pill.show("Starting…", dot: true)
        self.pill = pill

        Task {
            do {
                try await begin(displayID: displayID, area: area)
                state = .recording
                startedAt = Date()
                tick()
                let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.tick() }
                }
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
                if stopRequested { stop() }
            } catch {
                discard()
                becomeIdle()
                showError("Couldn't start recording", error.localizedDescription)
            }
        }
    }

    func stop() {
        switch state {
        case .idle, .stopping: return
        case .starting: stopRequested = true
        case .recording:
            state = .stopping
            Task { await finish() }
        }
    }

    /// Stops and waits until the file is saved (used when the app quits).
    func stopAndWait() async {
        guard isBusy else { return }
        stop()
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func begin(displayID: CGDirectDisplayID, area: RecordingArea) async throws {
        let ownIDs = Set([outline, pill?.window].compactMap { $0 }.map { CGWindowID($0.windowNumber) })
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        // Our windows only just appeared: give macOS a moment to list them.
        for _ in 0..<5 where !ownIDs.isSubset(of: Set(content.windows.map(\.windowID))) {
            try await Task.sleep(nanoseconds: 60_000_000)
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw RecordingError("That display isn't available any more.")
        }
        let filter = SCContentFilter(display: display,
                                     excludingWindows: content.windows.filter { ownIDs.contains($0.windowID) })
        let config = SCStreamConfiguration()
        config.sourceRect = area.sourceRect
        config.width = area.pixelWidth
        config.height = area.pixelHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = true
        config.queueDepth = 6

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("macscr-recording-\(UUID().uuidString).mp4")
        let writer = try RecordingWriter(url: url, width: area.pixelWidth, height: area.pixelHeight)
        writer.onFailure = { [weak self] in
            // macOS ended the stream (or the disk is full): keep what was recorded so far.
            Task { @MainActor in self?.stop() }
        }
        let stream = SCStream(filter: filter, configuration: config, delegate: writer)
        try stream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: writer.queue)
        try await stream.startCapture()
        self.stream = stream
        self.writer = writer
        tempURL = url
    }

    private func finish() async {
        timer?.invalidate()
        timer = nil
        outline?.orderOut(nil)
        outline = nil
        pill?.show("Saving…", dot: false)

        try? await stream?.stopCapture()       // throws if macOS already ended it
        stream = nil
        do {
            guard let writer, let tempURL else { throw RecordingError("Nothing was recorded.") }
            try await writer.finish()
            let url = try Output.deliverRecording(tempURL)
            self.writer = nil
            self.tempURL = nil
            showSaved(url)
        } catch {
            discard()
            showError("Couldn't save the recording", error.localizedDescription)
        }
        becomeIdle()
    }

    private func becomeIdle() {
        state = .idle
        let waiters = idleWaiters
        idleWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func discard() {
        outline?.orderOut(nil)
        outline = nil
        pill?.close()
        pill = nil
        stream = nil
        writer = nil
        if let tempURL { try? FileManager.default.removeItem(at: tempURL) }
        tempURL = nil
    }

    // MARK: On-screen controls

    private func tick() {
        guard state == .recording else { return }
        let s = Int(Date().timeIntervalSince(startedAt))
        let time = s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                             : String(format: "%d:%02d", s / 60, s % 60)
        let key = Settings.enabled ? " (\(Settings.shortcut.displayString))" : ""
        pill?.show("\(time)  ·  Stop\(key)", dot: true)
    }

    private func showSaved(_ url: URL) {
        guard let pill else { return }
        let folder = FileManager.default.displayName(atPath: url.deletingLastPathComponent().path)
        pill.show("Saved to \(folder)  ·  Show in Finder", dot: false)
        pill.onClick = { [weak pill] in
            NSWorkspace.shared.activateFileViewerSelecting([url])
            pill?.close()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak pill] in
            MainActor.assumeIsolated {
                pill?.close()
                if let pill, self?.pill === pill { self?.pill = nil }
            }
        }
    }

    private func showError(_ title: String, _ message: String) {
        // Not modal inside this task: quitting may be waiting for it to end.
        DispatchQueue.main.async {
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = message
            alert.runModal()
        }
    }

    private static func makeOutline(around rect: NSRect, on screen: NSScreen) -> NSWindow {
        let gap: CGFloat = 3
        let frame = rect.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY).insetBy(dx: -gap, dy: -gap)
        let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.configureAsRecordingOverlay()
        window.ignoresMouseEvents = true
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        view.layer?.borderColor = NSColor.systemRed.cgColor
        view.layer?.borderWidth = 2
        view.layer?.cornerRadius = 4
        window.contentView = view
        window.setFrame(frame, display: true)
        window.orderFrontRegardless()
        return window
    }
}

struct RecordingError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The recorded area, lined up with whole pixels. Video needs even pixel sizes.
struct RecordingArea {
    let pixelWidth: Int
    let pixelHeight: Int
    let sourceRect: CGRect       // points, origin top-left (what ScreenCaptureKit wants)
    let cocoaRect: NSRect        // points, origin bottom-left
    let isWholeScreen: Bool

    init(rect: NSRect, screenSize: NSSize, scale: CGFloat) {
        let maxW = Int((screenSize.width * scale).rounded()), maxH = Int((screenSize.height * scale).rounded())
        // Very small areas can't be encoded, so there's a minimum size.
        func fit(_ start: CGFloat, _ length: CGFloat, _ limit: Int) -> (start: Int, length: Int) {
            let wanted = max(Int((length * scale).rounded()), 64)
            let size = min(wanted, limit) & ~1
            let origin = min(max(Int((start * scale).rounded()), 0), limit - size)
            return (origin, size)
        }
        let x = fit(rect.minX, rect.width, maxW)
        let y = fit(screenSize.height - rect.maxY, rect.height, maxH)
        pixelWidth = x.length
        pixelHeight = y.length
        sourceRect = CGRect(x: CGFloat(x.start) / scale, y: CGFloat(y.start) / scale,
                            width: CGFloat(x.length) / scale, height: CGFloat(y.length) / scale)
        cocoaRect = NSRect(x: sourceRect.minX, y: screenSize.height - sourceRect.maxY,
                           width: sourceRect.width, height: sourceRect.height)
        isWholeScreen = x.length >= maxW - 1 && y.length >= maxH - 1
    }
}

/// Receives frames from ScreenCaptureKit and writes them to the video file.
/// Everything mutable is only touched on `queue`.
final class RecordingWriter: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.tcord360.macscr.recording")
    /// Called (once) when recording can't go on.
    var onFailure: (() -> Void)?

    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var started = false
    private var finished = false
    private var lastSample: CMSampleBuffer?
    private var lastTime = CMTime.zero

    init(url: URL, width: Int, height: Int) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // H.264 plays everywhere but stops at about 4K; bigger screens use HEVC.
        let codec: AVVideoCodecType = (width > 4096 || height > 2304) ? .hevc : .h264
        let bitrate = min(max(Double(width * height) * 60 * 0.07, 2_000_000), 60_000_000)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(bitrate),
                AVVideoExpectedSourceFrameRateKey: 60,
            ],
        ])
        input.expectsMediaDataInRealTime = true
        super.init()
        guard writer.canAdd(input) else { throw RecordingError("This area can't be recorded.") }
        writer.add(input)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !finished, sample.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                          as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        append(sample)
    }

    private func append(_ sample: CMSampleBuffer) {
        let time = sample.presentationTimeStamp
        if !started {
            guard writer.startWriting() else { return fail() }
            writer.startSession(atSourceTime: time)
            started = true
        } else if time <= lastTime {
            return
        }
        lastSample = sample
        guard input.isReadyForMoreMediaData else { return }
        if input.append(sample) {
            lastTime = time
        } else {
            fail()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { self.fail() }
    }

    private func fail() {
        let handler = onFailure
        onFailure = nil
        handler?()
    }

    func finish() async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                self.finished = true
                self.onFailure = nil
                guard self.started, let last = self.lastSample else {
                    return done.resume(throwing: RecordingError("Nothing was recorded."))
                }
                guard self.writer.status == .writing else {
                    return done.resume(throwing: self.writer.error ?? RecordingError("The video couldn't be written."))
                }
                // Frames only arrive when something changes on screen, so repeat the last one
                // at the end: the video then lasts until the moment you stopped.
                var end = self.lastTime
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                if now > self.lastTime, self.input.isReadyForMoreMediaData {
                    let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: now,
                                                    decodeTimeStamp: .invalid)
                    if let copy = try? CMSampleBuffer(copying: last, withNewTiming: [timing]),
                       self.input.append(copy) {
                        end = now
                    }
                }
                self.lastSample = nil
                self.input.markAsFinished()
                self.writer.endSession(atSourceTime: end)
                self.writer.finishWriting {
                    if self.writer.status == .completed {
                        done.resume()
                    } else {
                        done.resume(throwing: self.writer.error ?? RecordingError("The video couldn't be written."))
                    }
                }
            }
        }
    }
}

// MARK: - Pill

private extension NSPanel {
    /// Floats above every app and Space without taking focus.
    func configureAsRecordingOverlay() {
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
    }
}

/// Small dark capsule at the top of the screen; the whole thing is one button.
@MainActor
final class RecordingPill {
    let window: NSPanel
    private let view = PillView()
    private let screenFrame: NSRect

    var onClick: (() -> Void)? {
        get { view.onClick }
        set { view.onClick = newValue }
    }

    init(screen: NSScreen) {
        screenFrame = screen.visibleFrame
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 30),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.configureAsRecordingOverlay()
        window.hasShadow = true
        window.contentView = view
    }

    func show(_ text: String, dot: Bool) {
        let size = view.set(text, dot: dot)
        window.setFrame(NSRect(x: (screenFrame.midX - size.width / 2).rounded(),
                               y: screenFrame.maxY - size.height - 8,
                               width: size.width, height: size.height), display: true)
        window.orderFrontRegardless()
    }

    func close() { window.orderOut(nil) }

    private final class PillView: NSView {
        var onClick: (() -> Void)?
        private let label = NSTextField(labelWithString: "")
        private let dotView = NSView()

        init() {
            super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.withAlphaComponent(0.8).cgColor
            layer?.cornerRadius = 15
            label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            label.textColor = .white
            dotView.wantsLayer = true
            dotView.layer?.backgroundColor = NSColor.systemRed.cgColor
            dotView.layer?.cornerRadius = 5
            addSubview(label)
            addSubview(dotView)
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        func set(_ text: String, dot: Bool) -> NSSize {
            label.stringValue = text
            label.sizeToFit()
            setAccessibilityLabel(text)
            dotView.isHidden = !dot
            dotView.frame = NSRect(x: 14, y: 10, width: 10, height: 10)
            let x: CGFloat = dot ? 32 : 16
            label.setFrameOrigin(NSPoint(x: x, y: ((30 - label.frame.height) / 2).rounded()))
            return NSSize(width: ceil(x + label.frame.width + 16), height: 30)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
        }
        override func accessibilityPerformPress() -> Bool { onClick?(); return true }
    }
}
