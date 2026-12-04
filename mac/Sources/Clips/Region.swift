import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

// MARK: - Region picker (⌥⇧S)

/// What the picker hands back. Rects are in Cocoa screen coordinates (bottom-left origin).
enum RegionChoice {
    case shot(CGRect)                 // left-drag: a still
    case record(CGRect, NSScreen)     // right-drag: a short video of just that box
    case window                       // Space: Apple's window picker
    case cancel                       // Escape
}

/// A dimmed overlay on every screen. Left-drag takes a screenshot, right-drag records a video of that
/// box, Space switches to Apple's window picker, Escape cancels. Replaces `screencapture -i` as the
/// first step of ⌥⇧S because Apple's picker can't tell a right-drag from a left-drag.
@MainActor
final class RegionPicker {
    private var panels: [NSPanel] = []
    private var done: ((RegionChoice) -> Void)?
    private var previousApp: NSRunningApplication?
    var isOpen: Bool { !panels.isEmpty }

    func open(_ done: @escaping (RegionChoice) -> Void) {
        guard panels.isEmpty else { return }
        self.done = done
        previousApp = NSWorkspace.shared.frontmostApplication
        let mouse = NSEvent.mouseLocation
        for screen in NSScreen.screens {
            let p = PickerPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            p.level = .screenSaver
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = false
            p.hidesOnDeactivate = false
            p.acceptsMouseMovedEvents = true
            let v = RegionView(frame: NSRect(origin: .zero, size: screen.frame.size))
            v.showHint = screen.frame.contains(mouse)
            v.onChoice = { [weak self] c in self?.finish(c, screen: screen) }
            p.contentView = v
            p.setFrame(screen.frame, display: true)
            p.orderFrontRegardless()
            panels.append(p)
            if screen.frame.contains(mouse) { p.makeKey(); p.makeFirstResponder(v) }
        }
        NSApp.activate()
        NSCursor.crosshair.set()
    }

    private func finish(_ c: RegionChoice, screen: NSScreen) {
        panels.forEach { $0.orderOut(nil) }
        panels = []
        NSCursor.arrow.set()
        // Give focus back to whatever app was in front, so the shot or recording shows it as it was.
        if let app = previousApp, app.processIdentifier != ProcessInfo.processInfo.processIdentifier { app.activate() }
        previousApp = nil
        let d = done
        done = nil
        if case .record(let r, _) = c { d?(.record(r, screen)) } else { d?(c) }
    }
}

final class PickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// One screen's overlay: dims everything but the box being dragged and shows its size.
final class RegionView: NSView {
    var onChoice: ((RegionChoice) -> Void)?
    var showHint = false
    private var start: CGPoint?
    private var current: CGPoint?
    private var right = false

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    private var box: CGRect? {
        guard let a = start, let b = current else { return nil }
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y)).integral
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.28).setFill()
        bounds.fill()
        if let r = box, r.width > 0, r.height > 0 {
            NSColor.clear.setFill()
            r.fill(using: .copy)
            let tint: NSColor = right ? .systemRed : .white
            tint.setStroke()
            let border = NSBezierPath(rect: r.insetBy(dx: -0.5, dy: -0.5))
            border.lineWidth = 1
            if right { border.setLineDash([6, 4], count: 2, phase: 0) }
            border.stroke()
            let label = (right ? "● Record  " : "") + "\(Int(r.width)) × \(Int(r.height))"
            pill(label, at: CGPoint(x: r.maxX, y: r.minY - 6), alignRight: true, red: right)
        } else if showHint {
            let text = "Drag for a screenshot   ·   Right-drag to record video   ·   Space for a window   ·   Esc"
            pill(text, at: CGPoint(x: bounds.midX, y: bounds.midY), center: true)
        }
    }

    /// A small dark label. `at` is its top-right corner (or centre).
    private func pill(_ s: String, at p: CGPoint, alignRight: Bool = false, center: Bool = false, red: Bool = false) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: center ? 13 : 11, weight: .semibold),
                                                    .foregroundColor: NSColor.white]
        let size = (s as NSString).size(withAttributes: attrs)
        let pad = CGSize(width: 9, height: 4)
        var r = CGRect(x: 0, y: 0, width: size.width + pad.width * 2, height: size.height + pad.height * 2)
        if center { r.origin = CGPoint(x: p.x - r.width / 2, y: p.y - r.height / 2) }
        else { r.origin = CGPoint(x: alignRight ? p.x - r.width : p.x, y: p.y - r.height) }
        if r.minY < 4 { r.origin.y = (box?.maxY ?? 0) + 6 }     // no room under the box: put it above
        r.origin.x = max(4, min(r.origin.x, bounds.width - r.width - 4))
        (red ? NSColor.systemRed.withAlphaComponent(0.9) : NSColor.black.withAlphaComponent(0.75)).setFill()
        NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        (s as NSString).draw(at: CGPoint(x: r.minX + pad.width, y: r.minY + pad.height), withAttributes: attrs)
    }

    private func begin(_ e: NSEvent, right: Bool) {
        window?.makeKey()
        showHint = false
        self.right = right
        start = convert(e.locationInWindow, from: nil)
        current = start
        needsDisplay = true
    }

    private func drag(_ e: NSEvent) {
        guard start != nil else { return }
        let p = convert(e.locationInWindow, from: nil)
        current = CGPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
        needsDisplay = true
    }

    private func end() {
        guard let r = box, let win = window else { return }
        start = nil; current = nil
        needsDisplay = true
        // A click without a drag does nothing, like Apple's picker.
        guard r.width >= 8, r.height >= 8 else { return }
        let onScreen = win.convertToScreen(r)
        onChoice?(right ? .record(onScreen, win.screen ?? NSScreen.screens[0]) : .shot(onScreen))
    }

    override func mouseDown(with e: NSEvent) { begin(e, right: false) }
    override func mouseDragged(with e: NSEvent) { drag(e) }
    override func mouseUp(with e: NSEvent) { if !right { end() } }
    override func rightMouseDown(with e: NSEvent) { begin(e, right: true) }
    override func rightMouseDragged(with e: NSEvent) { drag(e) }
    override func rightMouseUp(with e: NSEvent) { if right { end() } }

    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: onChoice?(.cancel)          // Escape
        case 49: onChoice?(.window)          // Space
        default: super.keyDown(with: e)
        }
    }
}

// MARK: - Recording just a box of the screen

/// Records one box of one display to a single mp4 (screen only, cursor included, no audio), ready to share as is.
final class RegionRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    let file: URL
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var started = false
    private let lock = NSLock()
    private let q = DispatchQueue(label: "clips.region", qos: .userInteractive)
    var onError: ((String) -> Void)?
    static let fps: Int32 = 30
    static let maxSide: CGFloat = 1920

    init(file: URL) { self.file = file }

    /// `rect` is in Cocoa screen coordinates and must sit on `screen`.
    @MainActor func start(rect: CGRect, screen: NSScreen) async throws {
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch { throw RecorderError.screenPermission }
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else { throw RecorderError.noDisplay }
        // Our own frame and stop button never end up in the video.
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])

        // The display's own points, top-left origin.
        let f = screen.frame
        let src = CGRect(x: rect.minX - f.minX, y: f.maxY - rect.maxY, width: rect.width, height: rect.height)
        let scale = min(screen.backingScaleFactor, Self.maxSide / max(rect.width, rect.height))
        let pw = max(16, Int(rect.width * scale) & ~1), ph = max(16, Int(rect.height * scale) & ~1)

        let cfg = SCStreamConfiguration()
        cfg.sourceRect = src
        cfg.width = pw
        cfg.height = ph
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: Self.fps)
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = true
        cfg.queueDepth = 8
        cfg.capturesAudio = false

        try? FileManager.default.removeItem(at: file)
        let w = try AVAssetWriter(outputURL: file, fileType: .mp4)
        w.shouldOptimizeForNetworkUse = true      // moov up front, so the link starts playing right away
        let bitrate = max(2_000_000, min(16_000_000, pw * ph * 5))
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: pw, AVVideoHeightKey: ph,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate,
                                              AVVideoExpectedSourceFrameRateKey: Self.fps,
                                              AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel]])
        i.expectsMediaDataInRealTime = true
        guard w.canAdd(i) else { throw RecorderError.writer("Can't write the video") }
        w.add(i)
        writer = w; input = i

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try await s.startCapture()
        stream = s
    }

    /// Stops and finalizes the file. Returns it, or nil if nothing was recorded.
    @MainActor func stop() async -> URL? {
        try? await stream?.stopCapture()
        stream = nil
        lock.lock(); let ok = started; lock.unlock()
        guard ok, let w = writer, let i = input, w.status == .writing else {
            try? FileManager.default.removeItem(at: file); return nil
        }
        i.markAsFinished()
        await w.finishWriting()
        return w.status == .completed ? file : nil
    }

    @MainActor func cancel() async {
        try? await stream?.stopCapture()
        stream = nil
        writer?.cancelWriting()
        try? FileManager.default.removeItem(at: file)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let w = writer, let i = input else { return }
        lock.lock(); defer { lock.unlock() }
        if !started {
            guard w.startWriting() else { return }
            w.startSession(atSourceTime: sb.presentationTimeStamp)
            started = true
        }
        if w.status == .writing, i.isReadyForMoreMediaData { i.append(sb) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onError?(error.localizedDescription) }
    }
}

// MARK: - On-screen frame + stop button while a box records

/// A red outline just outside the box being recorded. It's our window, so it never shows in the video.
final class FrameOutline: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemRed.setStroke()
        let p = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 4, yRadius: 4)
        p.lineWidth = 3
        p.stroke()
    }
}

final class RegionClock: ObservableObject {
    @Published var since = Date()
}

struct RegionControls: View {
    @ObservedObject var clock: RegionClock
    var stop: () -> Void
    var cancel: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Color.red).frame(width: 8, height: 8)
            TimelineView(.periodic(from: .now, by: 1)) { t in
                let s = max(0, Int(t.date.timeIntervalSince(clock.since)))
                Text(String(format: "%d:%02d", s / 60, s % 60))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(.white)
                    .frame(width: 38, alignment: .leading)
            }
            PreviewButton(icon: "stop.fill", text: "Stop", primary: true, action: stop)
                .help("Or right-click anywhere, or press ⌥⇧S")
            Button(action: cancel) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.8))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Throw this recording away")
        }
        .padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 5)
        .background(ZStack { VisualEffect(); Color.black.opacity(0.6) }.clipShape(Capsule()))
        .overlay(Capsule().strokeBorder(.white.opacity(0.1)))
        .environment(\.colorScheme, .dark)
        .padding(4)
    }
}
