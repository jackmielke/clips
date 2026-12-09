import AppKit
import SwiftUI
import AVFoundation
import Carbon.HIToolbox
import Combine
import UserNotifications

/// A floating, non-activating panel: it never steals focus from what you're recording.
final class FloatingPanel: NSPanel {
    init(size: NSSize, movable: Bool) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isMovableByWindowBackground = movable
        hidesOnDeactivate = false
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Live preview of the camera, at exactly the size and spot it will have in the finished video.
final class BubbleView: NSView {
    let preview: AVCaptureVideoPreviewLayer
    private let hideButton = NSButton()
    var onHide: (() -> Void)?
    init(session: AVCaptureSession) {
        preview = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        hideButton.image = NSImage(systemSymbolName: "eye.slash.fill", accessibilityDescription: "Hide camera")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        hideButton.isBordered = false
        hideButton.contentTintColor = .white
        hideButton.wantsLayer = true
        hideButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        hideButton.layer?.cornerRadius = 14
        hideButton.toolTip = "Turn camera off"
        hideButton.target = self
        hideButton.action = #selector(hideTapped)
        hideButton.alphaValue = 0
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        layer?.backgroundColor = NSColor.black.cgColor
        preview.videoGravity = .resizeAspectFill
        layer?.addSublayer(preview)
        addSubview(hideButton)
        watchSession(session)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func hideTapped() { onHide?() }
    override var mouseDownCanMoveWindow: Bool { true }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { NSAnimationContext.runAnimationGroup { $0.duration = 0.15; hideButton.animator().alphaValue = 1 } }
    override func mouseExited(with e: NSEvent) { NSAnimationContext.runAnimationGroup { $0.duration = 0.2; hideButton.animator().alphaValue = 0 } }
    override func layout() {
        super.layout()
        hideButton.frame = NSRect(x: bounds.maxX - 40, y: bounds.maxY - 40, width: 28, height: 28)
        preview.frame = bounds
        layer?.cornerRadius = bounds.width * 70 / 600
        applyMirror()
    }
    /// Show the camera like a mirror. Turning the camera on adds a fresh input, which gives the
    /// preview a fresh connection with default (unmirrored) settings, so this has to run every time
    /// that happens, not just on layout (which used to only come around on hover).
    func applyMirror() {
        guard let c = preview.connection, c.isVideoMirroringSupported else { return }
        if c.automaticallyAdjustsVideoMirroring { c.automaticallyAdjustsVideoMirroring = false }
        if !c.isVideoMirrored { c.isVideoMirrored = true }
    }
    private func watchSession(_ session: AVCaptureSession) {
        let names: [Notification.Name] = [.AVCaptureSessionDidStartRunning, .AVCaptureInputPortFormatDescriptionDidChange]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyMirror() }
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = MainActor.assumeIsolated { AppModel() }
    var bar: FloatingPanel!
    var bubble: FloatingPanel!
    var countdown: FloatingPanel!
    var status: NSStatusItem!
    var hotKey: EventHotKeyRef?
    var pauseHotKey: EventHotKeyRef?
    var shotHotKey: EventHotKeyRef?
    let picker = MainActor.assumeIsolated { RegionPicker() }
    var regionRecorder: RegionRecorder?
    var regionRestore: (() -> Void)?
    var regionFrame: FloatingPanel?
    var regionControls: FloatingPanel?
    var regionMonitors: [Any] = []
    var regionLimit: Task<Void, Never>?
    let shots = MainActor.assumeIsolated { ShotStore() }
    var preview: FloatingPanel?
    var previewHide: Task<Void, Never>?
    var markups: [String: NSWindow] = [:]
    var gallery: NSWindow?
    var previews: [NSWindow] = []
    var subs = Set<AnyCancellable>()
    var userMovedBar = false

    /// clips://toggle, clips://start, clips://stop, clips://save (finish without posting), clips://pause, clips://shot, clips://show — for Raycast, Shortcuts, voice, and Claude.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for url in urls {
                if url.host == "shot" { takeScreenshot(); continue }
                switch url.host {
                case "toggle": model.toggle()
                case "start": if case .recording = model.phase {} else { model.startCountdown() }
                case "stop": if case .recording = model.phase { model.stop() }
                case "save": if case .recording = model.phase { model.stop(post: false) }
                case "pause": model.togglePause()
                default: break
                }
                showBar()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { showBar() }
        return false
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        MainActor.assumeIsolated { setUp() }
    }

    @MainActor private func setUp() {
        // Bar
        let host = NSHostingView(rootView: ControlBar(m: model, hide: { [weak self] in self?.hideBar() }))
        host.sizingOptions = [.intrinsicContentSize]
        bar = FloatingPanel(size: host.fittingSize, movable: true)
        bar.contentView = host
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: bar, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepBarCentered() }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: bar, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.placing == false { self?.userMovedBar = true } }
        }

        // Camera bubble
        bubble = FloatingPanel(size: NSSize(width: 300, height: 300), movable: true)
        let bv = BubbleView(session: model.camera.session)
        bv.onHide = { [weak self] in self?.model.cameraOn = false }
        bubble.contentView = bv
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: bubble, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.bubbleMoved() }
        }

        // Countdown
        countdown = FloatingPanel(size: NSSize(width: 400, height: 400), movable: false)
        countdown.ignoresMouseEvents = true
        countdown.contentView = NSHostingView(rootView: CountdownView(m: model))

        // Menu bar
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Clips")
        status.button?.target = self
        status.button?.action = #selector(statusClicked)
        status.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        model.onLayoutChange = { [weak self] in self?.layout() }
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        model.onPosted = { [weak self] u, link, error in self?.notifyPosted(u, link: link, error: error) }
        model.onWatch = { [weak self] u in self?.watch(u) }
        model.onShot = { [weak self] link, error in self?.notifyShot(link: link, error: error) }
        model.onShotFile = { [weak self] file in
            guard let self else { return }
            self.showPreview(self.shots.add(file).slug)
        }
        shots.onUploaded = { [weak self] s in self?.model.lastLink = s.link }
        shots.onFailed = { [weak self] _, why in
            self?.notifyShot(link: nil, error: "The image is on your clipboard, but the upload failed: \(why)")
        }
        model.$uploads.sink { [weak self] _ in
            DispatchQueue.main.async { self?.phaseChanged(self?.model.phase ?? .idle) }
        }.store(in: &subs)
        model.$phase.sink { [weak self] phase in
            DispatchQueue.main.async { self?.phaseChanged(phase) }
        }.store(in: &subs)
        model.$pausedSince.sink { [weak self] since in
            DispatchQueue.main.async {
                guard let self, self.isRecording else { return }
                self.status.button?.image = NSImage(systemSymbolName: since != nil ? "pause.circle.fill" : "record.circle.fill",
                                                    accessibilityDescription: "Clips")
                self.status.button?.contentTintColor = since != nil ? .systemYellow : .systemRed
                self.bar.setContentSize(self.bar.contentView!.fittingSize)
                self.keepBarCentered()
            }
        }.store(in: &subs)

        let menu = NSMenu(), appItem = NSMenuItem()
        menu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Show Recording Bar", action: #selector(showBarAction), keyEquivalent: "n").target = self
        appMenu.addItem(withTitle: "Take Screenshot", action: #selector(screenshotAction), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Screenshots…", action: #selector(galleryAction), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "Library", action: #selector(openSite), keyEquivalent: "l").target = self
        appMenu.addItem(withTitle: "Recordings Folder", action: #selector(openLibrary), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Clips", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        NSApp.mainMenu = menu

        registerHotKey()
        watchSecureInput()
        model.applyCamera()
        layout()
        bar.orderFrontRegardless()
    }

    private var placing = false
    private var placingBubble = false
    @MainActor private var isRecording: Bool { if case .recording = model.phase { return true }; return false }

    /// Top-left-origin fractions of the screen, which is what render.py and the saved spot use.
    @MainActor private func normalized(_ r: NSRect, in f: NSRect) -> CGRect {
        CGRect(x: (r.minX - f.minX) / f.width, y: (f.maxY - r.maxY) / f.height, width: r.width / f.width, height: r.height / f.height)
    }

    @MainActor private func bubbleMoved() {
        guard !placingBubble, let f = model.display?.frame else { return }
        let n = normalized(bubble.frame, in: f)
        model.cameraRect = n
        model.cameraSpot = CGPoint(x: n.minX, y: n.minY)
    }

    @MainActor func layout() {
        guard let screen = model.display else { return }
        let f = screen.frame
        // Same geometry render.py uses: 600px square, 60px margin, on a 3024px-wide screen.
        let side = (f.width * 600 / 3024).rounded(), margin = (f.width * 60 / 3024).rounded()
        var origin = NSPoint(x: f.maxX - side - margin, y: f.minY + margin)
        if let saved = model.cameraSpot {   // where the user last dragged it, as fractions of the screen
            origin = NSPoint(x: f.minX + saved.x * f.width, y: f.maxY - saved.y * f.height - side)
        }
        origin.x = min(max(origin.x, f.minX), f.maxX - side)
        origin.y = min(max(origin.y, f.minY), f.maxY - side)
        placingBubble = true
        bubble.setFrame(NSRect(origin: origin, size: NSSize(width: side, height: side)), display: true)
        placingBubble = false
        model.cameraRect = normalized(bubble.frame, in: f)
        (bubble.contentView as? BubbleView)?.applyMirror()
        if model.cameraOn && (bar.isVisible || isRecording) { bubble.orderFrontRegardless() } else { bubble.orderOut(nil) }
        countdown.setFrame(NSRect(x: f.midX - 200, y: f.midY - 200, width: 400, height: 400), display: true)
        userMovedBar = false
        keepBarCentered()
    }

    @MainActor func keepBarCentered() {
        guard let screen = model.display else { return }
        placing = true
        let v = screen.visibleFrame
        let size = bar.frame.size
        if userMovedBar {
            // Keep the centre where the user dragged it while the bar changes width.
            let mid = bar.frame.midX
            bar.setFrameOrigin(NSPoint(x: mid - size.width / 2, y: bar.frame.minY))
        } else {
            bar.setFrameOrigin(NSPoint(x: v.midX - size.width / 2, y: v.minY + 56))
        }
        placing = false
    }

    @MainActor private func phaseChanged(_ p: Phase) {
        bar.setContentSize(bar.contentView!.fittingSize)
        keepBarCentered()
        if case .countdown = p { countdown.orderFrontRegardless() } else { countdown.orderOut(nil) }
        let recording: Bool = { if case .recording = p { return true }; return false }() || regionRecorder != nil
        status.button?.image = NSImage(systemSymbolName: regionRecorder != nil ? "stop.circle.fill" : recording ? "record.circle.fill" : "record.circle",
                                       accessibilityDescription: "Clips")
        status.button?.contentTintColor = recording ? .systemRed : nil
        status.button?.toolTip = nil
    }

    @MainActor func hideBar() {
        bar.orderOut(nil)
        // Hidden means hidden: the bubble goes and the camera light goes off too.
        if !isRecording { bubble.orderOut(nil); model.camera.setCamera(nil) }
    }

    @MainActor func showBar() {
        bar.orderFrontRegardless()
        model.applyCamera()
        layout()
    }

    @objc func statusClicked() {
        MainActor.assumeIsolated {
            if NSApp.currentEvent?.type == .rightMouseUp {
                let menu = NSMenu()
                if let app = secureInputApp {
                    menu.addItem(withTitle: "⌥⇧ shortcuts blocked: \(app.localizedName ?? "an app") has secure typing on",
                                 action: #selector(showSecureInputApp), keyEquivalent: "").target = self
                    menu.addItem(.separator())
                }
                menu.addItem(withTitle: "Take Screenshot  ⌥⇧S", action: #selector(screenshotAction), keyEquivalent: "").target = self
                menu.addItem(withTitle: "Screenshots…", action: #selector(galleryAction), keyEquivalent: "").target = self
                if model.lastLink != nil {
                    menu.addItem(withTitle: "Copy Last Link", action: #selector(copyLastLink), keyEquivalent: "").target = self
                }
                menu.addItem(withTitle: "Show Recordings Folder", action: #selector(openLibrary), keyEquivalent: "").target = self
                menu.addItem(withTitle: "Open Library", action: #selector(openSite), keyEquivalent: "").target = self
                menu.addItem(.separator())
                menu.addItem(withTitle: "Quit Clips", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
                status.menu = menu
                status.button?.performClick(nil)
                status.menu = nil
                return
            }
            if case .recording = model.phase { model.stop(); return }
            if bar.isVisible { hideBar() } else { showBar() }
        }
    }

    /// Uploads finish in the background, so say so wherever you are.
    @MainActor func notifyPosted(_ u: Upload, link: URL?, error: String?) {
        let c = UNMutableNotificationContent()
        c.title = link != nil ? "Link copied" : "Couldn't post your clip"
        c.body = link != nil ? u.title : (error ?? "Something went wrong")
        if let link { c.userInfo = ["link": link.absoluteString] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: u.id.uuidString, content: c, trigger: nil))
    }

    /// ⌥⇧S: our picker opens. Left-drag takes a screenshot, right-drag records that box as a video, Space
    /// switches to Apple's window picker. While a box is recording, ⌥⇧S stops it.
    /// The bar and camera bubble step aside meanwhile, so they never end up in the picture.
    @MainActor func takeScreenshot() {
        if regionRecorder != nil { stopRegionRecording(); return }
        guard !picker.isOpen else { return }
        closePreview()
        let barWasUp = bar.isVisible, bubbleWasUp = bubble.isVisible
        bar.orderOut(nil); bubble.orderOut(nil)
        let restore = { [weak self] in
            guard let self else { return }
            if barWasUp { self.bar.orderFrontRegardless() }
            if bubbleWasUp { self.bubble.orderFrontRegardless() }
        }
        picker.open { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .cancel: restore()
            case .window: self.model.screenshot(args: ["-iW"], done: restore)
            case .shot(let r):
                // screencapture wants global points with the origin at the top left of the main screen.
                let top = NSScreen.screens[0].frame.maxY - r.maxY
                let spec = "\(Int(r.minX.rounded())),\(Int(top.rounded())),\(Int(r.width.rounded())),\(Int(r.height.rounded()))"
                self.model.screenshot(args: ["-R", spec], done: restore)
            case .record(let r, let screen):
                self.startRegionRecording(r, on: screen, restore: restore)
            }
        }
    }

    // MARK: Region recordings (right-drag in the ⌥⇧S picker)

    @MainActor func startRegionRecording(_ rect: CGRect, on screen: NSScreen, restore: @escaping () -> Void) {
        if case .recording = model.phase { restore(); notifyShot(link: nil, error: "Finish the current recording first"); return }
        let m = model
        if m.micOn { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
        let rec = RegionRecorder(file: AppModel.newRecordingFile(), camera: m.camera,
                                 audio: .init(mic: m.micOn ? m.selectedMic : nil, systemAudio: m.systemAudioOn,
                                              micVolume: m.micVolume, systemVolume: m.systemVolume))
        regionRecorder = rec
        regionRestore = restore
        rec.onError = { [weak self] why in
            guard let self, self.regionRecorder === rec else { return }
            self.stopRegionRecording()
            self.notifyShot(link: nil, error: "The recording stopped: \(why)")
        }
        Task { @MainActor in
            do { try await rec.start(rect: rect, screen: screen) } catch {
                self.endRegionUI()
                self.notifyShot(link: nil, error: "Couldn't record that area: \(error.localizedDescription)")
                return
            }
            guard self.regionRecorder === rec else { return }
            self.showRegionUI(rect, on: screen)
        }
    }

    @MainActor private func showRegionUI(_ rect: CGRect, on screen: NSScreen) {
        let frame = FloatingPanel(size: .zero, movable: false)
        frame.ignoresMouseEvents = true
        frame.contentView = FrameOutline()
        frame.setFrame(rect.insetBy(dx: -5, dy: -5), display: true)
        frame.orderFrontRegardless()
        regionFrame = frame

        let clock = RegionClock()
        let host = NSHostingView(rootView: RegionControls(
            clock: clock,
            stop: { [weak self] in self?.stopRegionRecording() },
            cancel: { [weak self] in self?.cancelRegionRecording() }))
        let size = host.fittingSize
        let controls = FloatingPanel(size: size, movable: true)
        controls.contentView = host
        // Under the box, or above it when there's no room, or inside its bottom edge as a last resort.
        let v = screen.frame
        var y = rect.minY - size.height - 4
        if y < v.minY { y = rect.maxY + 4 }
        if y + size.height > v.maxY { y = rect.minY + 4 }
        let x = min(max(rect.midX - size.width / 2, v.minX + 4), v.maxX - size.width - 4)
        controls.setFrameOrigin(NSPoint(x: x, y: y))
        controls.orderFrontRegardless()
        regionControls = controls

        // Right-click anywhere stops it too (the click still reaches the app under it).
        let onRight: (NSEvent) -> Void = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.stopRegionRecording() } }
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .rightMouseDown, handler: onRight) { regionMonitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown, handler: { e in onRight(e); return nil }) {
            regionMonitors.append(m)
        }
        status.button?.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Clips")
        status.button?.contentTintColor = .systemRed
        // A safety net so a forgotten recording can't fill the disk.
        regionLimit = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10 * 60))
            guard !Task.isCancelled else { return }
            self?.stopRegionRecording()
        }
    }

    @MainActor private func endRegionUI() {
        regionMonitors.forEach(NSEvent.removeMonitor)
        regionMonitors = []
        regionLimit?.cancel(); regionLimit = nil
        regionFrame?.orderOut(nil); regionFrame = nil
        regionControls?.orderOut(nil); regionControls = nil
        regionRecorder = nil
        regionRestore?(); regionRestore = nil
        phaseChanged(model.phase)
    }

    /// Finishes the video: saved in ~/Pictures/Clips, the file goes on the clipboard, and it uploads like a screenshot.
    @MainActor func stopRegionRecording() {
        guard let rec = regionRecorder else { return }
        endRegionUI()
        Task { @MainActor in
            guard let file = await rec.stop() else {
                self.notifyShot(link: nil, error: "Nothing was recorded")
                return
            }
            AppModel.copyFile(file)
            self.showPreview(self.shots.add(file).slug)
        }
    }

    @MainActor func cancelRegionRecording() {
        guard let rec = regionRecorder else { return }
        endRegionUI()
        Task { @MainActor in await rec.cancel() }
    }

    @MainActor func notifyShot(link: URL?, error: String?) {
        let c = UNMutableNotificationContent()
        c.title = link != nil ? "Screenshot copied" : "Couldn't get a screenshot link"
        c.body = link?.absoluteString ?? (error ?? "Something went wrong")
        if let link { c.userInfo = ["link": link.absoluteString] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    @objc func screenshotAction() { MainActor.assumeIsolated { takeScreenshot() } }
    @objc func galleryAction() { MainActor.assumeIsolated { showGallery() } }

    // MARK: Screenshot preview, markup and list

    /// The little card in the bottom-right corner after a capture: Mark up, Copy link, All.
    /// It goes away by itself after a few seconds, but stays while the mouse is on it.
    @MainActor func showPreview(_ slug: String) {
        closePreview()
        let view = ShotPreview(
            store: shots, slug: slug,
            edit: { [weak self] in
                self?.closePreview()
                if let s = self?.shots.shot(slug) { self?.openMarkup(s) }
            },
            all: { [weak self] in self?.closePreview(); self?.showGallery() },
            close: { [weak self] in self?.closePreview() },
            hover: { [weak self] inside in
                if inside { self?.previewHide?.cancel() } else { self?.schedulePreviewHide() }
            })
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        let panel = FloatingPanel(size: size, movable: false)
        panel.contentView = host
        let v = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        panel.setFrameOrigin(NSPoint(x: v.maxX - size.width - 6, y: v.minY + 6))
        panel.orderFrontRegardless()
        preview = panel
        schedulePreviewHide()
    }

    @MainActor func schedulePreviewHide() {
        previewHide?.cancel()
        previewHide = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.closePreview()
        }
    }

    @MainActor func closePreview() {
        previewHide?.cancel()
        preview?.orderOut(nil)
        preview = nil
    }

    /// Opens a markup window. Save overwrites the png, puts it on the clipboard and re-uploads it to the same link.
    @MainActor func openMarkup(_ shot: Shot) {
        if shot.isVideo { NSWorkspace.shared.open(shot.url); return }
        if let w = markups[shot.slug] { NSApp.activate(); w.makeKeyAndOrderFront(nil); return }
        guard let doc = MarkupDoc(file: shot.url) else { return }
        let slug = shot.slug
        let canvas = MarkupCanvas(doc: doc)
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let v = screen.visibleFrame, scale = screen.backingScaleFactor
        let natural = NSSize(width: doc.pixel.width / scale, height: doc.pixel.height / scale)
        let fit = min(1, v.width * 0.85 / natural.width, (v.height * 0.85 - 50) / natural.height)
        let size = NSSize(width: max(760, natural.width * fit), height: max(420, natural.height * fit + 50))
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                           styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        win.title = "Mark up screenshot"
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: MarkupEditor(
            doc: doc, canvas: canvas,
            save: { [weak self, weak win] in
                canvas.commitText()
                guard let self else { return }
                if !doc.marks.isEmpty, let png = doc.render() {
                    self.shots.replace(slug, png: png)
                    AppModel.copyImage(png)
                }
                win?.close()
                self.showPreview(slug)
            },
            cancel: { [weak win] in win?.close() }))
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.markups[slug] = nil }
        }
        markups[slug] = win
        win.center()
        NSApp.activate()
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(canvas)
    }

    /// Every screenshot, newest first, each with Mark up, Copy link and Open.
    @MainActor func showGallery() {
        if gallery == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 620),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Screenshots"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: ShotsGallery(
                store: shots,
                edit: { [weak self] s in self?.openMarkup(s) },
                take: { [weak self] in self?.takeScreenshot() }))
            w.center()
            gallery = w
        }
        NSApp.activate()
        gallery?.makeKeyAndOrderFront(nil)
    }
    @objc func copyLastLink() { MainActor.assumeIsolated { model.copyLink() } }

    @objc func openLibrary() {
        try? FileManager.default.createDirectory(at: AppModel.library, withIntermediateDirectories: true)
        NSWorkspace.shared.open(AppModel.library)
    }
    @objc func openSite() { NSWorkspace.shared.open(URL(string: "https://jack-clips.vercel.app/library")!) }
    @objc func showBarAction() { MainActor.assumeIsolated { showBar() } }

    // MARK: Secure typing
    // While any app has secure event input on (a focused password field, or Chrome leaving it on after one),
    // macOS swallows hot keys that use only ⌥ and ⇧, so ⌥⇧R/P/S silently do nothing. Watch for it and say so.
    var secureInputApp: NSRunningApplication?
    private var secureSince: Date?
    private var warnedPID: pid_t = 0

    private func watchSecureInput() {
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSecureInput() }
        }
    }

    @MainActor private func checkSecureInput() {
        let info = CGSessionCopyCurrentDictionary() as? [String: Any]
        let pid = (info?["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value ?? 0
        let app = pid > 0 && pid != getpid() ? NSRunningApplication(processIdentifier: pid) : nil
        guard let app else {
            if secureInputApp != nil { secureInputApp = nil; phaseChanged(model.phase) }
            secureSince = nil; warnedPID = 0
            return
        }
        if secureInputApp?.processIdentifier != pid { secureInputApp = app; secureSince = Date() }
        status.button?.toolTip = "⌥⇧ shortcuts blocked: \(app.localizedName ?? "an app") has secure typing on"
        if !isRecording { status.button?.contentTintColor = .systemOrange }
        // Typing a password takes a few seconds; still on after 20 s means it's stuck, so say it once.
        if let since = secureSince, Date().timeIntervalSince(since) > 20, warnedPID != pid {
            warnedPID = pid
            let c = UNMutableNotificationContent()
            c.title = "Clips shortcuts are blocked"
            c.body = "\(app.localizedName ?? "Another app") has secure typing on, so ⌥⇧S, ⌥⇧R and ⌥⇧P can't get through. Click out of its password field, or quit and reopen it."
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "secure-input", content: c, trigger: nil))
        }
    }

    @objc func showSecureInputApp() { secureInputApp?.activate() }

    // ⌥⇧R starts and stops a recording from anywhere, ⌥⇧P pauses and resumes it, ⌥⇧S takes a screenshot. Carbon hot keys need no Accessibility grant.
    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx!).takeUnretainedValue()
            var key = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if key.id == 3 { me.takeScreenshot(); return }
                    if !me.bar.isVisible { me.showBar() }
                    if key.id == 2 { me.model.togglePause() } else { me.model.toggle() }
                }
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        RegisterEventHotKey(UInt32(kVK_ANSI_R), UInt32(optionKey | shiftKey), EventHotKeyID(signature: 0x434C5053, id: 1),
                            GetApplicationEventTarget(), 0, &hotKey)
        RegisterEventHotKey(UInt32(kVK_ANSI_P), UInt32(optionKey | shiftKey), EventHotKeyID(signature: 0x434C5053, id: 2),
                            GetApplicationEventTarget(), 0, &pauseHotKey)
        RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(optionKey | shiftKey), EventHotKeyID(signature: 0x434C5053, id: 3),
                            GetApplicationEventTarget(), 0, &shotHotKey)
    }
}


extension AppDelegate: UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    /// Clicking "Link copied" opens the clip; clicking a failure brings the bar back with Retry.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let link = (response.notification.request.content.userInfo["link"] as? String).flatMap(URL.init(string:))
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let link { NSWorkspace.shared.open(link) } else { self.showBar() }
            }
        }
        done()
    }
}
