import AppKit
import AVFoundation
import ScreenCaptureKit

/// Host-clock milliseconds. Every track and every mouse event is timed against this one clock,
/// so the files line up without any guessing at render time.
func hostNowMs() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds * 1000 }

enum RecorderError: LocalizedError {
    case screenPermission, noDisplay, writer(String)
    var errorDescription: String? {
        switch self {
        case .screenPermission: return "Screen recording is off for Clips"
        case .noDisplay: return "That display is gone"
        case .writer(let w): return w
        }
    }
}

/// Pauses cut out of the timeline. Every track runs through the same cuts, so they stay in sync
/// and the files come out as if the paused time never happened.
final class PauseClock {
    private let lock = NSLock()
    private var gaps: [(start: CMTime, end: CMTime)] = []
    private var pausedAt: CMTime?

    var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return pausedAt != nil }

    func pause() {
        lock.lock(); defer { lock.unlock() }
        if pausedAt == nil { pausedAt = CMClockGetTime(CMClockGetHostTimeClock()) }
    }

    func resume() {
        lock.lock(); defer { lock.unlock() }
        guard let p = pausedAt else { return }
        gaps.append((p, CMClockGetTime(CMClockGetHostTimeClock())))
        pausedAt = nil
    }

    /// Total time spent paused so far, counting a pause that is still going.
    func pausedMs(now: Double = hostNowMs()) -> Double {
        lock.lock(); defer { lock.unlock() }
        let done = gaps.reduce(0) { $0 + CMTimeSubtract($1.end, $1.start).seconds * 1000 }
        return done + (pausedAt.map { now - $0.seconds * 1000 } ?? 0)
    }

    /// nil means the sample touches paused time and should be dropped. Otherwise, how far to pull
    /// it back so it lands right after the previous kept sample.
    func shift(for sb: CMSampleBuffer) -> CMTime? {
        let pts = sb.presentationTimeStamp
        let dur = sb.duration.isValid ? sb.duration : .zero
        let end = CMTimeAdd(pts, dur)
        lock.lock(); defer { lock.unlock() }
        if let p = pausedAt, end > p { return nil }
        var shift = CMTime.zero
        for g in gaps {
            if pts < g.end && end > g.start { return nil }
            if pts >= g.end { shift = CMTimeAdd(shift, CMTimeSubtract(g.end, g.start)) }
        }
        return shift
    }
}

/// A copy of `sb` with every timestamp moved by `shift`.
func retimed(_ sb: CMSampleBuffer, by shift: CMTime) -> CMSampleBuffer {
    var count: CMItemCount = 0
    CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
    var timing = [CMSampleTimingInfo](repeating: .invalid, count: count)
    CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &timing, entriesNeededOut: nil)
    for i in timing.indices {
        timing[i].presentationTimeStamp = CMTimeAdd(timing[i].presentationTimeStamp, shift)
        if timing[i].decodeTimeStamp.isValid { timing[i].decodeTimeStamp = CMTimeAdd(timing[i].decodeTimeStamp, shift) }
    }
    var out: CMSampleBuffer?
    CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: count,
                                          sampleTimingArray: &timing, sampleBufferOut: &out)
    return out ?? sb
}

/// One output file with one input. Starts on the first sample at or after `start`, so every
/// file shares the same zero.
final class TrackWriter {
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    private var started = false
    private let lock = NSLock()
    /// Audio only: where the next sample should land. An m4a stores samples back to back with no
    /// timestamps, so a buffer that never arrives (or that the writer refuses) would pull everything
    /// after it earlier and the voice slowly runs ahead of the picture. Holes get filled with silence.
    private var nextAudio: CMTime?
    /// Samples the writer wasn't ready for. Saved to metadata.json so a glitchy clip says why.
    private(set) var dropped = 0
    let name: String
    /// Why the writer gave up (a full disk, usually), once it has.
    var failure: String? {
        writer.status == .failed ? (writer.error?.localizedDescription ?? "the writer failed") : nil
    }

    init(url: URL, type: AVFileType, input: AVAssetWriterInput) throws {
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: type)
        name = url.lastPathComponent
        // Write the file as a movie header plus a fragment every 2 seconds instead of one header at the
        // very end. If the app crashes, the Mac loses power or the disk fills up before finishWriting,
        // everything up to the last fragment still plays. Without this a 15 minute recording was left
        // as raw data with no header at all and had to be rebuilt by hand (recover.py).
        writer.movieFragmentInterval = CMTime(value: 2, timescale: 1)
        self.input = input
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw RecorderError.writer("Can't write \(url.lastPathComponent)") }
        writer.add(input)
    }

    func append(_ sb: CMSampleBuffer, start: CMTime) {
        lock.lock(); defer { lock.unlock() }
        guard sb.presentationTimeStamp >= start else { return }
        if !started {
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: start)
            started = true
        }
        guard writer.status == .writing, input.isReadyForMoreMediaData else { dropped += 1; return }
        guard input.mediaType == .audio, let asbd = sb.formatDescription?.audioStreamBasicDescription else {
            input.append(sb); return
        }
        let pts = sb.presentationTimeStamp
        let rate = CMTimeScale(asbd.mSampleRate.rounded())
        if let next = nextAudio {
            let gap = CMTimeSubtract(pts, next)
            // Overlapping what's already written: skip it rather than push the timeline later.
            if gap.seconds < -0.010 { return }
            if gap.seconds > 0.010 {
                var at = next
                while at < pts, input.isReadyForMoreMediaData {
                    let to = min(pts, CMTimeAdd(at, CMTime(value: 1, timescale: 1)))
                    guard let quiet = silence(like: sb, asbd: asbd, from: at, to: to) else { break }
                    input.append(quiet)
                    at = to
                }
            }
        }
        if input.isReadyForMoreMediaData, input.append(sb) {
            nextAudio = CMTimeAdd(pts, CMTime(value: CMTimeValue(sb.numSamples), timescale: rate))
        }
    }

    /// Finalizes the file. Returns why it couldn't, or nil when it's fine (or never started).
    @discardableResult func finish() async -> String? {
        lock.lock()
        let wasStarted = started
        lock.unlock()
        guard wasStarted else { return nil }
        if let failure { return "\(name): \(failure)" }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed ? nil : "\(name): \(failure ?? "couldn't finish writing")"
    }
}

/// Silent PCM in the same format as `sb`, covering `from` up to `to`.
func silence(like sb: CMSampleBuffer, asbd: AudioStreamBasicDescription, from: CMTime, to: CMTime) -> CMSampleBuffer? {
    guard asbd.mFormatID == kAudioFormatLinearPCM, let fmt = sb.formatDescription else { return nil }
    let frames = Int((CMTimeSubtract(to, from).seconds * asbd.mSampleRate).rounded())
    guard frames > 0 else { return nil }
    let planes = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? Int(asbd.mChannelsPerFrame) : 1
    let bytes = frames * Int(asbd.mBytesPerFrame) * planes
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
                                             blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                             dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
                                             blockBufferOut: &block) == kCMBlockBufferNoErr, let block,
          CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) == kCMBlockBufferNoErr
    else { return nil }
    var out: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmt,
                                                         sampleCount: frames, presentationTimeStamp: from,
                                                         packetDescriptions: nil, sampleBufferOut: &out)
    return out
}

/// Records screen, system audio, camera, mic and the mouse into the same folder layout Screen
/// Studio uses, so `render.py` treats both the same way.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate,
                      AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {

    struct Options {
        var displayID: CGDirectDisplayID
        var camera: AVCaptureDevice?
        var mic: AVCaptureDevice?
        var systemAudio: Bool
        var cameraRect: CGRect?
        /// Mix levels, 0...1, applied when the clip is rendered (the raw tracks stay untouched).
        var systemVolume: Double = 0.5
        var micVolume: Double = 1.0
    }

    let folder: URL
    private var rec: URL { folder.appendingPathComponent("recording") }
    private let camera: CameraController
    private var stream: SCStream?
    private var screenW: TrackWriter?, sysW: TrackWriter?, camW: TrackWriter?, micW: TrackWriter?
    /// Invalid until go(): CMTime counts invalid as later than any time, so nothing is written before then.
    private var start = CMTime.invalid
    private let startLock = NSLock()
    private var startMs: Double = 0
    private var displayID: CGDirectDisplayID = 0
    private var pointWidth: CGFloat = 0
    private var cameraRect: CGRect?
    private var volumes = (system: 0.5, mic: 1.0)
    private var trackInfo: [String: Any] = [:]
    /// Files that didn't finish cleanly, saved to metadata.json and shown when posting fails.
    private(set) var problems: [String] = []
    private let mouse = MouseLogger()
    private let pauses = PauseClock()
    // A game or a busy browser can hog the Mac; at default priority our capture callbacks lost out
    // and whole seconds of screen, camera and mic went missing. Capture runs at the top QoS.
    private let screenQ = DispatchQueue(label: "clips.screen", qos: .userInteractive)
    private let audioQ = DispatchQueue(label: "clips.sysaudio", qos: .userInteractive)
    var onStreamError: ((String) -> Void)?
    static let fps: Int32 = 30
    static let maxCaptureSide: CGFloat = 2560

    init(folder: URL, camera: CameraController) {
        self.folder = folder
        self.camera = camera
    }

    /// Everything slow (permissions, writers, the mic, starting the stream) happens here, during the
    /// countdown. Samples arrive but are dropped until go(), so the clip starts the moment it ends.
    @MainActor func prepare(_ o: Options) async throws {
        try FileManager.default.createDirectory(at: rec, withIntermediateDirectories: true)

        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch { throw RecorderError.screenPermission }
        guard let display = content.displays.first(where: { $0.displayID == o.displayID }) ?? content.displays.first
        else { throw RecorderError.noDisplay }

        // Our own bar, bubble and countdown never end up in the video.
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])

        // Clips are published at up to 1920 wide and 30 fps (render.py, add-clip.sh), so capturing the
        // full Retina size at 60 fps only made the Mac work harder. Capture 30 fps, longest side at
        // most 2560: still sharper than the output, and render.py scales the cursor to match.
        let scale = NSScreen.screens.first { $0.displayID == display.displayID }?.backingScaleFactor ?? 2
        pointWidth = CGFloat(display.width)
        let fit = min(scale, Self.maxCaptureSide / CGFloat(max(display.width, display.height)))
        let pw = Int(CGFloat(display.width) * fit) & ~1, ph = Int(CGFloat(display.height) * fit) & ~1

        let cfg = SCStreamConfiguration()
        cfg.width = pw
        cfg.height = ph
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: Self.fps)
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = false               // redrawn from the mouse log, bigger and smoother
        cfg.queueDepth = 8                    // more slack before frames drop when the Mac is busy
        cfg.capturesAudio = o.systemAudio
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2

        screenW = try TrackWriter(url: rec.appendingPathComponent("channel-2-display-0.mp4"), type: .mp4,
            input: AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: pw, AVVideoHeightKey: ph,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 12_000_000,
                                                  AVVideoExpectedSourceFrameRateKey: Self.fps,
                                                  AVVideoAllowFrameReorderingKey: false,
                                                  AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel]]))
        if o.systemAudio {
            sysW = try TrackWriter(url: rec.appendingPathComponent("channel-1-system-audio-0.m4a"), type: .m4a,
                                   input: AVAssetWriterInput(mediaType: .audio, outputSettings: aac(channels: 2)))
        }
        if o.camera != nil {
            // Encode at the size the camera output actually delivers. This used to read activeFormat
            // (1080p), so every 720p frame got scaled back up and encoded at nearly twice the pixels.
            let d = camera.outputSize
            camW = try TrackWriter(url: rec.appendingPathComponent("channel-4-webcam-0.mp4"), type: .mp4,
                input: AVAssetWriterInput(mediaType: .video, outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: d.width, AVVideoHeightKey: d.height,
                    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 3_000_000,
                                                      AVVideoExpectedSourceFrameRateKey: 30,
                                                      AVVideoAllowFrameReorderingKey: false]]))
        }
        if o.mic != nil {
            micW = try TrackWriter(url: rec.appendingPathComponent("channel-3-microphone-0.m4a"), type: .m4a,
                                   input: AVAssetWriterInput(mediaType: .audio, outputSettings: aac(channels: 1)))
        }

        cameraRect = o.cameraRect
        volumes = (o.systemVolume, o.micVolume)
        // Sizes recover.py needs to rebuild a track that never got finalized.
        trackInfo = ["screen": ["width": pw, "height": ph, "fps": Int(Self.fps)],
                     "camera": camW == nil ? NSNull() : ["width": Int(camera.outputSize.width), "height": Int(camera.outputSize.height)],
                     "systemAudioChannels": sysW == nil ? 0 : 2, "micChannels": micW == nil ? 0 : 1]
        // Written now and again at the end, so a recording that never finishes still says how it was made.
        writeMetadata(durationMs: 0, inProgress: true)
        displayID = display.displayID

        camera.recordingSink = self
        try camera.attachMic(o.mic)

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: screenQ)
        if o.systemAudio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQ) }
        try await s.startCapture()
        stream = s
    }

    /// Starts the clip: every track's zero is now.
    @MainActor func go() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        startLock.lock(); start = now; startLock.unlock()
        startMs = now.seconds * 1000
        mouse.start(display: displayID, folder: rec, startMs: startMs, pauses: pauses)
    }

    var isPaused: Bool { pauses.isPaused }

    /// The first file that stopped accepting video or audio mid-recording (a full disk, usually).
    var writerFailure: String? {
        [screenW, sysW, camW, micW].compactMap { w in w?.failure.map { "\(w!.name): \($0)" } }.first
    }

    /// Saves the mouse log and metadata so far, so a crash loses at most the last few seconds of either.
    @MainActor func checkpoint() {
        mouse.checkpoint()
        writeMetadata(durationMs: hostNowMs() - startMs - pauses.pausedMs(now: hostNowMs()), inProgress: true)
    }

    /// Stops writing without stopping capture, so resuming is instant.
    func pause() { pauses.pause() }

    func resume() {
        pauses.resume()
        mouse.resumed()
    }

    /// Stops everything and writes metadata. Returns the project folder.
    @MainActor func finish() async -> URL {
        let endMs = hostNowMs()
        let pausedMs = pauses.pausedMs(now: endMs)
        try? await stream?.stopCapture()
        stream = nil
        // A new recording may already have started while this one saves; leave its camera and mic alone.
        if camera.recordingSink === self {
            camera.recordingSink = nil
            camera.attachMicSilently(nil)
        }
        mouse.stop()
        for w in [screenW, sysW, camW, micW] {
            if let problem = await w?.finish() { problems.append(problem) }
        }
        writeMetadata(durationMs: endMs - startMs - pausedMs, inProgress: false)
        return folder
    }

    @MainActor func cancel() async {
        _ = await finish()
        try? FileManager.default.removeItem(at: folder)
    }

    private func aac(channels: Int) -> [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: channels,
         AVEncoderBitRateKey: channels == 1 ? 128_000 : 192_000]
    }

    private func writeMetadata(durationMs: Double, inProgress: Bool) {
        let session: [String: Any] = ["processTimeStartMs": 0, "durationMs": durationMs]
        let dropped = ["screen": screenW?.dropped, "systemAudio": sysW?.dropped,
                       "camera": camW?.dropped, "mic": micW?.dropped].compactMapValues { $0 }
        var meta: [String: Any] = ["recorder": "Clips 1.0", "tracks": trackInfo,
                                   "audio": ["systemVolume": volumes.system, "micVolume": volumes.mic],
                                   "droppedSamples": dropped,
                                   "recorders": [
            ["id": "channel-2-display", "configuration": ["pointWidth": pointWidth], "sessions": [session]],
            ["id": "channel-0-input", "sessions": [session]],
        ] + (cameraRect.map { r in [["id": "channel-4-webcam", "configuration": ["x": r.minX, "y": r.minY, "size": r.width], "sessions": [session]]] } ?? [])]
        if inProgress { meta["inProgress"] = true }
        if !problems.isEmpty { meta["problems"] = problems }
        if let data = try? JSONSerialization.data(withJSONObject: meta, options: .prettyPrinted) {
            try? data.write(to: rec.appendingPathComponent("metadata.json"), options: .atomic)
        }
    }

    // MARK: ScreenCaptureKit

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        switch type {
        case .screen:
            // Idle frames carry no picture; the previous frame simply stays up longer.
            guard let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
            write(sb, to: screenW)
        case .audio:
            write(sb, to: sysW)
        default: break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onStreamError?(error.localizedDescription) }
    }

    // MARK: Camera + mic (delivered by CameraController)

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        let fixed = camera.toHostClock(sb)
        write(fixed, to: output is AVCaptureVideoDataOutput ? camW : micW)
    }

    private func write(_ sb: CMSampleBuffer, to w: TrackWriter?) {
        guard let w, let shift = pauses.shift(for: sb) else { return }
        startLock.lock(); let start = self.start; startLock.unlock()
        w.append(shift == .zero ? sb : retimed(sb, by: CMTimeMultiply(shift, multiplier: -1)), start: start)
    }
}

/// The camera session lives for as long as the camera is on, so the bubble can preview it before
/// recording starts. The mic joins only while recording, so the orange dot means "recording".
final class CameraController: NSObject {
    let session = AVCaptureSession()
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private var camInput: AVCaptureDeviceInput?
    private var micInput: AVCaptureDeviceInput?
    private let q = DispatchQueue(label: "clips.camera", qos: .userInteractive)
    /// The mic gets its own queue so a slow camera frame can never hold up (and drop) audio.
    private let micQ = DispatchQueue(label: "clips.mic", qos: .userInteractive)
    /// What the video output delivers: the camera scaled to fit 1280x720, keeping its shape.
    private(set) var outputSize = (width: 1280, height: 720)
    weak var recordingSink: (AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate)? {
        didSet {
            videoOut.setSampleBufferDelegate(recordingSink, queue: q)
            audioOut.setSampleBufferDelegate(recordingSink, queue: micQ)
        }
    }

    override init() {
        super.init()
        session.beginConfiguration()
        // The facecam ends up a 600 px square, so 720p is plenty and much lighter than 1080p.
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        videoOut.alwaysDiscardsLateVideoFrames = true
        if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
        if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
        session.commitConfiguration()
    }

    var cameraDevice: AVCaptureDevice? { camInput?.device }

    func setCamera(_ device: AVCaptureDevice?) {
        session.beginConfiguration()
        if let i = camInput { session.removeInput(i); camInput = nil }
        if let d = device, let i = try? AVCaptureDeviceInput(device: d), session.canAddInput(i) {
            session.addInput(i); camInput = i
            let dim = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
            let fit = min(1, 1280 / Double(max(dim.width, 1)), 720 / Double(max(dim.height, 1)))
            outputSize = (Int(Double(dim.width) * fit) & ~1, Int(Double(dim.height) * fit) & ~1)
            videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                      kCVPixelBufferWidthKey as String: outputSize.width,
                                      kCVPixelBufferHeightKey as String: outputSize.height]
        }
        session.commitConfiguration()
        updateRunning()
    }

    func attachMic(_ device: AVCaptureDevice?) throws {
        attachMicSilently(device)
    }

    func attachMicSilently(_ device: AVCaptureDevice?) {
        session.beginConfiguration()
        if let i = micInput { session.removeInput(i); micInput = nil }
        if let d = device, let i = try? AVCaptureDeviceInput(device: d), session.canAddInput(i) {
            session.addInput(i); micInput = i
        }
        session.commitConfiguration()
        updateRunning()
    }

    private func updateRunning() {
        let want = camInput != nil || micInput != nil
        q.async { [session] in
            if want && !session.isRunning { session.startRunning() }
            if !want && session.isRunning { session.stopRunning() }
        }
    }

    /// Capture buffers are stamped on the session clock; move them onto the host clock that
    /// ScreenCaptureKit and the mouse log use. Usually a no-op.
    func toHostClock(_ sb: CMSampleBuffer) -> CMSampleBuffer {
        guard let clock = session.synchronizationClock else { return sb }
        let host = CMClockGetHostTimeClock()
        if CFEqual(clock, host) { return sb }
        let pts = sb.presentationTimeStamp
        let shift = CMTimeSubtract(CMSyncConvertTime(pts, from: clock, to: host), pts)
        if abs(shift.seconds) < 0.001 { return sb }
        return retimed(sb, by: shift)
    }
}

/// Logs mouse moves and clicks in display points, plus every cursor shape it sees, in Screen
/// Studio's JSON shapes.
final class MouseLogger {
    private var monitors: [Any] = []
    private var moves: [[String: Any]] = [], clicks: [[String: Any]] = []
    private var cursors: [String: [String: Any]] = [:]
    private var folder: URL?
    private var bounds = CGRect.zero
    private var startMs: Double = 0
    private var lastCursorCheck: Double = 0
    private var cursorId = "arrow"
    private var pauses: PauseClock?

    func start(display: CGDirectDisplayID, folder: URL, startMs: Double, pauses: PauseClock) {
        self.folder = folder
        self.startMs = startMs
        self.pauses = pauses
        bounds = CGDisplayBounds(display)
        try? FileManager.default.createDirectory(at: folder.appendingPathComponent("cursors"), withIntermediateDirectories: true)
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged,
                                          .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e) }) {
            monitors.append(m)
        }
        sampleCursor(force: true)
        let p = CGEvent(source: nil)?.location ?? .zero
        record(type: "mouseMoved", at: p, button: nil)
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        checkpoint()
    }

    /// Writes the log so far. Called every few seconds while recording and once at the end.
    func checkpoint() {
        guard let folder else { return }
        write(moves, to: folder.appendingPathComponent("mousemoves-0.json"))
        write(clicks, to: folder.appendingPathComponent("mouseclicks-0.json"))
        write(Array(cursors.values), to: folder.appendingPathComponent("cursors.json"))
    }

    /// Puts the pointer back where it is now, so the redrawn cursor doesn't glide across the cut.
    func resumed() {
        record(type: "mouseMoved", at: CGEvent(source: nil)?.location ?? .zero, button: nil)
    }

    private func handle(_ e: NSEvent) {
        if pauses?.isPaused == true { return }
        let p = e.cgEvent?.location ?? CGEvent(source: nil)?.location ?? .zero
        sampleCursor(force: false)
        switch e.type {
        case .leftMouseDown, .rightMouseDown:
            record(type: "mouseDown", at: p, button: e.type == .leftMouseDown ? "left" : "right")
        case .leftMouseUp, .rightMouseUp:
            record(type: "mouseUp", at: p, button: e.type == .leftMouseUp ? "left" : "right")
        default:
            record(type: "mouseMoved", at: p, button: nil)
        }
    }

    private func record(type: String, at p: CGPoint, button: String?) {
        let now = hostNowMs()
        var ev: [String: Any] = ["type": type, "x": p.x - bounds.minX, "y": p.y - bounds.minY,
                                 "cursorId": cursorId, "processTimeMs": now - startMs - (pauses?.pausedMs(now: now) ?? 0),
                                 "unixTimeMs": Date().timeIntervalSince1970 * 1000, "activeModifiers": []]
        if let button { ev["button"] = button; clicks.append(ev) } else { moves.append(ev) }
    }

    /// The system cursor's look changes (arrow, hand, I-beam...). Save each new one as a PNG once.
    private func sampleCursor(force: Bool) {
        let now = hostNowMs()
        guard force || now - lastCursorCheck > 150, let c = NSCursor.currentSystem else { return }
        lastCursorCheck = now
        let img = c.image
        guard let tiff = img.tiffRepresentation else { return }
        var h = Hasher(); h.combine(tiff); h.combine(c.hotSpot.x); h.combine(c.hotSpot.y)
        let id = "c" + String(UInt(bitPattern: h.finalize()), radix: 36)
        cursorId = id
        guard cursors[id] == nil, let folder else { return }
        cursors[id] = ["id": id, "hotSpot": ["x": c.hotSpot.x, "y": c.hotSpot.y],
                       "standardSize": ["width": img.size.width, "height": img.size.height], "systemCursor": true]
        let best = img.representations.max { $0.pixelsWide < $1.pixelsWide }
        if let cg = (best as? NSBitmapImageRep)?.cgImage ?? img.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
            try? png.write(to: folder.appendingPathComponent("cursors/\(id).png"))
        }
    }

    private func write(_ obj: Any, to url: URL) {
        if let d = try? JSONSerialization.data(withJSONObject: obj) { try? d.write(to: url, options: .atomic) }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
