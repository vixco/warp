// One streamed display: ScreenCaptureKit capture -> hardware encoder -> the
// client's viewer window, plus that window's input coming back.
//
// Design rules that keep it feeling local:
//  * Frames only exist when the screen changes (ScreenCaptureKit is damage
//    driven), so an idle desktop costs the Mac nothing.
//  * Never queue. If the encoder or the network is busy, the frame is dropped
//    and the NEWEST frame is encoded the moment there is room, so latency
//    stays bounded and the picture always ends on the true final state.
//  * When the screen goes still, the last frame is re-encoded once or twice so
//    text settles to full sharpness.

import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo

final class VideoSession: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Options {
        var displayID: CGDirectDisplayID
        var hevc: Bool
        var quality: Double
        /// Favour the shortest delay over the highest frame rate.
        var lowLatency: Bool
        var cursorInVideo: Bool
    }

    let conn: ClientConnection
    private(set) var options: Options
    private let queue: DispatchQueue
    private unowned let engine: Engine

    private var stream: SCStream?
    private var encoder: Encoder?
    private(set) var width = 0
    private(set) var height = 0
    private var nativeHz = 60.0
    private(set) var fps = 60.0
    private var targetBitrate = 20_000_000
    private var stopped = false
    private var startedAt: UInt64 = 0
    private var triedScreenshot = false
    private var restarting = false
    private var restartAttempts = 0

    // Frame pipeline state (all on `queue`).
    private var lastBuffer: CVPixelBuffer?
    private var lastCaptureUs: UInt64 = 0
    private var lastSubmitUs: UInt64 = 0
    private var inflight = 0
    private var pendingLatest = false
    private var wantKey = true
    private var seq: UInt32 = 0
    private var ackedSeq: UInt32 = 0
    private var everAcked = false
    private var clientDecodeQueue = 0
    private var refineCount = 0
    private var timer: DispatchSourceTimer?

    // Adaptive bitrate.
    private var congestedTicks = 0
    private var cleanTicks = 0

    // Rolling statistics.
    private var statCaptured = 0
    private var statCallbacks = 0
    private var lastCallbackUs: UInt64 = 0
    private var watchFromUs: UInt64 = 0
    /// When the viewer last said anything (it pings every second).
    private let lastHeard = Atomic<UInt64>(nowMicros())
    private var statSent = 0
    private var statDropped = 0
    private var statBytes = 0
    private var statEncodeUs: UInt64 = 0
    private var lastStatsUs: UInt64 = 0
    private var tickCount = 0

    /// Upper bound applied while another display has the user's attention and
    /// the encoder budget is tight (0 = no limit).
    var unfocusedCap = 0.0

    init(conn: ClientConnection, options: Options, engine: Engine) {
        self.conn = conn
        self.options = options
        self.engine = engine
        self.queue = DispatchQueue(label: "warp.video.\(conn.id)", qos: .userInteractive)
        super.init()
    }

    var displayID: CGDirectDisplayID { return options.displayID }
    var pixelRate: Double { return Double(width * height) * fps }

    // MARK: - Lifecycle

    func start() {
        queue.async { [weak self] in self?.findDisplay(attempt: 0) }
    }

    private func findDisplay(attempt: Int) {
        if stopped { return }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self = self else { return }
            self.queue.async {
                if self.stopped { return }
                if let display = content?.displays.first(where: { $0.displayID == self.options.displayID }) {
                    self.begin(display: display)
                } else if attempt < (self.restarting ? 40 : 15) {
                    // A freshly created virtual display can take a moment to
                    // show up in ScreenCaptureKit's list, and while the Mac's
                    // displays are being rearranged (lid closed or opened) it
                    // can briefly drop out of it.
                    self.queue.asyncAfter(deadline: .now() + 0.25) { self.findDisplay(attempt: attempt + 1) }
                } else {
                    let reason = error.map { "\($0.localizedDescription)" } ?? "display not found"
                    self.fail(reason)
                }
            }
        }
    }

    private func begin(display: SCDisplay) {
        var w = display.width, h = display.height
        if let spec = engine.displays.spec(for: options.displayID) {
            // Our own display: what we created it with is the truth. macOS can
            // take seconds to report a new display's mode to this process.
            w = spec.width
            h = spec.height
            nativeHz = spec.hz
        } else if let mode = CGDisplayCopyDisplayMode(options.displayID) {
            w = mode.pixelWidth
            h = mode.pixelHeight
            nativeHz = mode.refreshRate > 1 ? mode.refreshRate : 60
        }
        // Encoders want even dimensions.
        w -= w % 2
        h -= h % 2
        if encoder == nil || w != width || h != height {
            width = w
            height = h
            applyRatePolicy()
            encoder?.invalidate()
            guard let enc = Encoder(width: width, height: height, hevc: options.hevc,
                                    bitrate: targetBitrate, fps: fps,
                                    lowLatency: options.lowLatency) else {
                fail("hardware encoder unavailable")
                return
            }
            encoder = enc
            inflight = 0
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let s = SCStream(filter: filter, configuration: makeConfiguration(), delegate: self)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            retryOrFail("capture output: \(error.localizedDescription)")
            return
        }
        stream = s
        s.startCapture { [weak self] error in
            guard let self = self else { return }
            self.queue.async {
                guard self.stream === s, !self.stopped else { return }
                if let error = error {
                    self.stream = nil
                    self.retryOrFail("capture: \(error.localizedDescription)")
                    return
                }
                // A fresh picture, also when nothing on the screen moves.
                self.startedAt = nowMicros()
                self.lastCallbackUs = self.startedAt
                self.lastBuffer = nil
                self.triedScreenshot = false
                self.wantKey = true
                self.restartAttempts = 0
                if self.restarting {
                    self.restarting = false
                } else {
                    self.lastStatsUs = self.startedAt
                    self.sendReady()
                    self.startTimer()
                }
            }
        }
    }

    /// The Mac's displays changed (the lid was closed or opened, a monitor was
    /// plugged in). A healthy capture carries on by itself; send a fresh full
    /// picture, and let the watchdog in `tick` restart a capture that went quiet.
    func displayChanged() {
        queue.async { [weak self] in
            guard let self = self, !self.stopped else { return }
            self.wantKey = true
            self.watchFromUs = nowMicros()
        }
    }

    private func restartCapture() {
        guard !stopped, !restarting, encoder != nil else { return }
        restarting = true
        if let old = stream {
            stream = nil
            try? old.removeStreamOutput(self, type: .screen)
            old.stopCapture { _ in }
        }
        findDisplay(attempt: 0)
    }

    private func retryOrFail(_ reason: String) {
        restartAttempts += 1
        guard restartAttempts <= 12, !stopped else { fail(reason); return }
        logLine("video \(conn.id): \(reason); retrying")
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, !self.stopped else { return }
            self.restarting = true
            self.findDisplay(attempt: 0)
        }
    }

    private func applyRatePolicy() {
        fps = FrameRatePolicy.rate(width: width, height: height, nativeHz: nativeHz,
                                   lowLatency: options.lowLatency)
        targetBitrate = FrameRatePolicy.bitrate(width: width, height: height, fps: fps,
                                                hevc: options.hevc, quality: options.quality)
    }

    private func makeConfiguration() -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = width
        c.height = height
        c.minimumFrameInterval = CMTime(value: 1000, timescale: CMTimeScale((fps * 1000).rounded()))
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.showsCursor = options.cursorInVideo
        c.queueDepth = 5
        c.scalesToFit = false
        c.colorSpaceName = CGColorSpace.sRGB
        return c
    }

    private func sendReady() {
        conn.sendJSON([
            "t": "ready", "w": width, "h": height, "fps": fps, "hz": nativeHz,
            "codec": options.hevc ? "hevc" : "h264",
            "cursor": options.cursorInVideo ? "video" : "local",
            "mode": options.lowLatency ? "responsive" : "smooth",
            "input": engine.input.trusted,
        ])
        engine.sessionStarted(self)
    }

    private func fail(_ reason: String) {
        logLine("video \(conn.id): \(reason)")
        conn.sendJSON(restarting ? ["t": "gone"] : ["t": "error", "error": reason])
        conn.close()
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self, !self.stopped else { return }
            self.stopped = true
            self.timer?.cancel()
            self.timer = nil
            if let s = self.stream {
                s.stopCapture { _ in }
                self.stream = nil
            }
            self.encoder?.invalidate()
            self.encoder = nil
            self.lastBuffer = nil
        }
    }

    // MARK: - Capture

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, !stopped, stream === self.stream else { return }
        statCallbacks += 1
        lastCallbackUs = nowMicros()
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let raw = info[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        accept(buffer)
    }

    private func accept(_ buffer: CVPixelBuffer) {
        let now = nowMicros()
        lastBuffer = buffer
        lastCaptureUs = now
        refineCount = 0
        statCaptured += 1
        trySubmit()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            // Only the stream in use matters; one we replaced reports here too.
            guard let self = self, !self.stopped, stream === self.stream else { return }
            logLine("video \(self.conn.id): capture stopped (\(error.localizedDescription)); restarting")
            self.restartCapture()
        }
    }

    // MARK: - Encode + send

    private func congested() -> Bool {
        if conn.pendingBytes > 1_500_000 { return true }
        if clientDecodeQueue > 4 { return true }
        if everAcked {
            let outstanding = Int(seq &- ackedSeq)
            if outstanding > max(4, Int(fps * 0.06)) { return true }
        }
        return false
    }

    private func throttled(now: UInt64) -> Bool {
        // Until the pointer has been somewhere, nothing counts as unfocused.
        let focus = engine.input.focusedDisplay.get()
        guard unfocusedCap > 0, focus != 0, focus != options.displayID else { return false }
        return Double(now - lastSubmitUs) < 1_000_000 / unfocusedCap * 0.9
    }

    /// Encodes the newest captured frame if the pipeline has room.
    private func trySubmit() {
        guard !stopped, let buffer = lastBuffer else { return }
        let now = nowMicros()
        // Low-latency mode works on one frame at a time; the normal mode is a
        // pipeline that only reaches full speed with several frames in it.
        if inflight >= (options.lowLatency ? 1 : 4) || throttled(now: now) {
            pendingLatest = true
            return
        }
        if congested() {
            pendingLatest = true
            statDropped += 1
            congestedTicks += 1
            return
        }
        pendingLatest = false
        submit(buffer, captureUs: lastCaptureUs)
    }

    private func submit(_ buffer: CVPixelBuffer, captureUs: UInt64) {
        guard let encoder = encoder else { return }
        inflight += 1
        seq &+= 1
        let mySeq = seq
        let key = wantKey
        wantKey = false
        let submitted = nowMicros()
        lastSubmitUs = submitted
        encoder.encode(buffer, ptsMicros: captureUs, forceKey: key) { [weak self] data, isKey in
            guard let self = self else { return }
            let finished = nowMicros()
            if var frame = data {
                let encodeUs = UInt32(truncatingIfNeeded: finished &- submitted)
                frame.withUnsafeMutableBytes { raw in
                    raw[0] = 1
                    // bit 0: key frame, bit 1: a re-send of an older capture
                    // (sharpening pass or key frame), not a fresh frame.
                    raw[1] = (isKey ? 1 : 0) | (submitted &- captureUs > 50_000 ? 2 : 0)
                    raw.storeBytes(of: mySeq.littleEndian, toByteOffset: 4, as: UInt32.self)
                    raw.storeBytes(of: captureUs.littleEndian, toByteOffset: 8, as: UInt64.self)
                    raw.storeBytes(of: encodeUs.littleEndian, toByteOffset: 16, as: UInt32.self)
                    raw.storeBytes(of: UInt32(0), toByteOffset: 20, as: UInt32.self)
                }
                let size = frame.count
                self.conn.sendBinary(frame)
                self.queue.async {
                    self.inflight -= 1
                    self.statSent += 1
                    self.statBytes += size
                    self.statEncodeUs += UInt64(encodeUs)
                    if self.pendingLatest { self.trySubmit() }
                }
            } else {
                self.queue.async {
                    self.inflight -= 1
                    self.wantKey = true
                    if self.pendingLatest { self.trySubmit() }
                }
            }
        }
    }

    // MARK: - Housekeeping tick

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        if stopped { return }
        tickCount += 1
        let now = nowMicros()

        if pendingLatest || wantKey {
            trySubmit()
        } else if inflight == 0, lastBuffer != nil, refineCount < 2,
                  now - lastCaptureUs > UInt64(120_000 * (refineCount + 1)) {
            // Screen went still: spend a frame making the final image sharp.
            refineCount += 1
            trySubmit()
        }

        // A viewer that has been silent this long is gone (its computer slept,
        // the cable was pulled): stop encoding for nobody.
        if now > lastHeard.get(), now - lastHeard.get() > 8_000_000 {
            logLine("video \(conn.id): viewer went silent; closing")
            conn.close()
            return
        }

        // ScreenCaptureKit reports on every refresh, also when nothing on the
        // screen moves. Silence means the capture died without saying so
        // (displays rearranged, lid closed, the Mac woke up): start it again.
        let quietLimit: UInt64 = now - watchFromUs < 5_000_000 ? 1_200_000 : 2_500_000
        if stream != nil, !restarting, now - startedAt > 1_500_000, now - lastCallbackUs > quietLimit {
            logLine("video \(conn.id): capture went quiet; restarting")
            restartCapture()
        }

        // A display that never produced a first frame (fully static at
        // connect): grab one directly so the client is not left on black.
        if lastBuffer == nil, !triedScreenshot, now - startedAt > 900_000 {
            triedScreenshot = true
            grabFirstFrame()
        }

        if tickCount % 25 == 0 { adaptBitrate() }
        if now - lastStatsUs >= 1_000_000 { reportStats(now: now) }
    }

    private func grabFirstFrame() {
        guard #available(macOS 14.0, *) else { return }
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, _ in
            guard let self = self,
                  let display = content?.displays.first(where: { $0.displayID == self.options.displayID }) else { return }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = self.makeConfiguration()
            SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config) { sample, _ in
                guard let sample = sample, let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
                self.queue.async {
                    if self.stopped || self.lastBuffer != nil { return }
                    self.accept(buffer)
                }
            }
        }
    }

    /// Backs the bitrate off while the link cannot keep up and restores it
    /// gradually once it can. On a healthy LAN this never moves.
    private func adaptBitrate() {
        guard let encoder = encoder else { return }
        if congestedTicks > 0 {
            cleanTicks = 0
            let lowered = max(4_000_000, Int(Double(encoder.bitrate) * 0.75))
            encoder.setBitrate(lowered)
        } else {
            cleanTicks += 1
            if cleanTicks >= 6, encoder.bitrate < targetBitrate {
                encoder.setBitrate(min(targetBitrate, Int(Double(encoder.bitrate) * 1.2)))
            }
        }
        congestedTicks = 0
    }

    private func reportStats(now: UInt64) {
        let seconds = Double(now - lastStatsUs) / 1_000_000
        lastStatsUs = now
        guard seconds > 0 else { return }
        let sent = Double(statSent) / seconds
        let message: [String: Any] = [
            "t": "st",
            "fps": (sent * 10).rounded() / 10,
            "cap": (Double(statCaptured) / seconds).rounded(),
            "cb": (Double(statCallbacks) / seconds).rounded(),
            "drop": statDropped,
            "mbps": (Double(statBytes) * 8 / seconds / 1_000_000 * 10).rounded() / 10,
            "enc": statSent > 0 ? Double(statEncodeUs) / Double(statSent) / 1000 : 0,
            "target": Double(encoder?.bitrate ?? 0) / 1_000_000,
            "rate": fps,
        ]
        conn.sendJSON(message)
        statCaptured = 0; statCallbacks = 0; statSent = 0; statDropped = 0; statBytes = 0; statEncodeUs = 0
    }

    // MARK: - Messages from the viewer

    /// Called on the network queue.
    func handle(_ m: [String: Any]) {
        guard let t = m.string("t") else { return }
        lastHeard.set(nowMicros())
        switch t {
        case "ping":
            conn.sendJSON(["t": "pong", "c": m["c"] ?? 0, "h": Double(nowMicros()) / 1000])
        case "a":
            let s = UInt32(truncatingIfNeeded: m.int("s") ?? 0)
            let q = m.int("q") ?? 0
            queue.async { [weak self] in
                guard let self = self else { return }
                self.ackedSeq = s
                self.everAcked = true
                self.clientDecodeQueue = q
                if self.pendingLatest { self.trySubmit() }
            }
        case "key":
            queue.async { [weak self] in
                self?.wantKey = true
                self?.trySubmit()
            }
        case "cfg":
            queue.async { [weak self] in self?.reconfigure(m) }
        default:
            engine.input.handle(m)
        }
    }

    private func reconfigure(_ m: [String: Any]) {
        if let q = m.double("quality") {
            options.quality = min(max(q, 0.3), 3)
            applyRatePolicy()
            encoder?.setBitrate(targetBitrate)
        }
        conn.sendJSON(["t": "rate", "fps": fps, "hz": nativeHz])
    }

    /// Switches between a local cursor (drawn by the client) and one baked
    /// into the video, used only when the cursor image cannot be read.
    func setCursorInVideo(_ inVideo: Bool) {
        queue.async { [weak self] in
            guard let self = self, self.options.cursorInVideo != inVideo else { return }
            self.options.cursorInVideo = inVideo
            self.stream?.updateConfiguration(self.makeConfiguration()) { _ in }
            self.conn.sendJSON(["t": "cursor-mode", "mode": inVideo ? "video" : "local"])
        }
    }
}
