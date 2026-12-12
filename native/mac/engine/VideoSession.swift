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
    private var firstSentUs: UInt64 = 0
    private var compatible = false
    private var clientDecodeQueue = 0
    private var refineCount = 0
    private static let refineAfterUs: [UInt64] = [55_000, 110_000, 170_000, 240_000, 320_000, 410_000,
                                                  510_000, 620_000, 740_000, 870_000, 1_010_000, 1_160_000]
    private var timer: DispatchSourceTimer?

    // Adaptive bitrate.
    private var lastCongestedUs: UInt64 = 0
    /// The rate at which the link last choked.
    private var ceiling = 0
    /// What moving pictures are encoded at right now (the target, or less
    /// while the link is choking).
    private var rateNow = 0
    /// True while a still picture is being sharpened at a much higher rate.
    private var boosted = false
    /// The time the encoder is told, which never has a gap in it. The encoder
    /// budgets by these times: told that a second went by without a frame, it
    /// spends that second's bits on what comes next, so the first frames of a
    /// window being dragged after a quiet moment came out almost three times
    /// too big (measured: 350 KB a frame instead of 130) and choked the link
    /// exactly when it mattered.
    private var encoderClockUs: UInt64 = 0
    private var lastStampedCaptureUs: UInt64 = 0
    private var lastAckUs: UInt64 = 0
    private var ackPatienceUs: UInt64 = 1_000_000

    // How the link is doing, read from how long the viewer takes to answer.
    //
    // What leaves this Mac first waits in buffers that hold megabytes (the
    // kernel's, the Wi-Fi's) before anything here can see it backing up. Sent
    // into a link that carries less than the picture needs, a quarter of a
    // second of video was waiting in there (measured at 25 Mbit/s: 200 ms
    // behind, 300 at worst). The only early sign is the viewer's answer
    // arriving later than it does on an empty link, so that is what holds
    // frames back.
    /// When each frame left for the viewer, by sequence number (0: not yet).
    private var sentAtUs = [UInt64](repeating: 0, count: 256)
    private var sentSize = [Int](repeating: 0, count: 256)
    /// The shortest recent time from sending a frame to hearing it was shown.
    private var answerBaseUs: UInt64 = 0
    private var answerBaseNextUs = UInt64.max
    private var answerBaseSinceUs: UInt64 = 0
    /// What an answer usually takes (a slow-moving average).
    private var answerUsualUs = 0.0
    /// The newest frame had to wait for the link (not for the encoder).
    private var heldByLink = false
    private var windowSent = 0
    private var windowCaptured = 0
    /// Captured frames that were never sent because the link was not ready.
    private var windowLost = 0
    private var windowAnswered = 0
    private var windowAnsweredBytes = 0
    private var lossyWindows = 0
    private var stalledWindows = 0
    /// What got through in each of the last five windows (bits a second).
    private var delivered = [Int](repeating: 0, count: 5)
    private var deliveredAt = 0
    // For the log.
    private var logSinceUs: UInt64 = 0
    private var logSent = 0, logCaptured = 0, logBytes = 0, logHeld = 0, logCuts = 0
    private var logAnswerSumUs: UInt64 = 0, logAnswerMaxUs: UInt64 = 0, logAnswerN = 0
    private var viewerDelayMs = 0.0, viewerRttMs = 0.0, viewerDecodeMs = 0.0

    // Rolling statistics.
    private var statCaptured = 0
    private var statCallbacks = 0
    private var statCaptureDelayUs = 0.0
    private var statCaptureDelayN = 0
    private static let ticksToMicros: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1000.0
    }()
    private var lastCallbackUs: UInt64 = 0
    private var watchFromUs: UInt64 = 0
    /// The capture was started again only because it had been silent; the
    /// first picture of the new one is compared with the last one shown.
    private var probing = false
    /// Set with `probing`, until the new capture reports that it runs.
    private var keepPicture = false
    /// How long a capture may be silent before it is started again. Grows
    /// while every restart finds the screen unchanged.
    private var quietPatienceUs: UInt64 = 2_500_000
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
                                    bitrate: targetBitrate, fps: fps, compatible: compatible) else {
                fail("hardware encoder unavailable")
                return
            }
            encoder = enc
            rateNow = targetBitrate
            boosted = false
            forgetInflight()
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
                self.startedAt = nowMicros()
                self.lastCallbackUs = self.startedAt
                self.triedScreenshot = false
                self.restartAttempts = 0
                // (The new capture's first frame may already have come in.)
                if self.keepPicture && self.lastBuffer != nil {
                    self.keepPicture = false
                } else {
                    // A fresh picture, also when nothing on the screen moves.
                    self.keepPicture = false
                    self.probing = false
                    self.lastBuffer = nil
                    self.wantKey = true
                }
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
            self.quietPatienceUs = 2_500_000
        }
    }

    /// `probe`: the capture is only suspected dead (it was silent). The
    /// viewer keeps its picture, and gets a new one only if the screen turns
    /// out to have changed.
    private func restartCapture(probe: Bool = false) {
        guard !stopped, !restarting, encoder != nil else { return }
        restarting = true
        probing = probe && lastBuffer != nil
        keepPicture = probing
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
        fps = FrameRatePolicy.rate(width: width, height: height, nativeHz: nativeHz)
        targetBitrate = FrameRatePolicy.bitrate(width: width, height: height, fps: fps,
                                                hevc: options.hevc, quality: options.quality,
                                                compatible: compatible)
    }

    /// Frames have been going out for seconds and the viewer has not shown
    /// one: its decoder does not take this stream. Start again with the plain
    /// one, once.
    private func fallBackIfUnseen(now: UInt64) {
        guard !compatible, !everAcked, firstSentUs != 0, now &- firstSentUs > 4_000_000 else { return }
        compatible = true
        applyRatePolicy()
        logLine("video \(conn.id): viewer shows no picture; switching to the compatible stream (\(targetBitrate / 1_000_000) Mbit/s)")
        encoder?.invalidate()
        forgetInflight()
        encoder = Encoder(width: width, height: height, hevc: options.hevc, bitrate: targetBitrate, fps: fps,
                          compatible: true)
        if encoder == nil { fail("hardware encoder unavailable"); return }
        rateNow = targetBitrate
        boosted = false
        wantKey = true
        trySubmit()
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
            self.forgetInflight()
            self.lastBuffer = nil
        }
    }

    /// Frames handed to an encoder that was just thrown away may never come
    /// back; take them out of the shared count so other displays do not wait
    /// for them.
    private func forgetInflight() {
        let lost = inflight
        inflight = 0
        if lost > 0 { engine.encoderBusy.mutate { $0 = max(0, $0 - lost) } }
    }

    private func frameLeftEncoder() {
        guard inflight > 0 else { return }
        inflight -= 1
        var idle = false
        engine.encoderBusy.mutate { $0 = max(0, $0 - 1); idle = $0 == 0 }
        // Displays that held back for this one get their turn right away.
        if idle, unfocusedCap > 0 { engine.encoderFree(after: self) }
    }

    /// The encoder is free: send the frame this display was holding back.
    func kick() {
        queue.async { [weak self] in
            guard let self = self, !self.stopped, self.pendingLatest else { return }
            self.trySubmit()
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
        // After a pause the capture sometimes hands over the picture that is
        // already on the viewer's screen (always after a restart for silence,
        // and now and then by itself). Sending it again would start a second
        // of sharpening for nothing, so it is compared first; that takes a
        // fraction of a millisecond and only happens after a pause.
        let now = lastCallbackUs
        if probing || now &- lastCaptureUs > 300_000, let last = lastBuffer, VideoSession.samePicture(last, buffer) {
            if probing {
                // Silent because nothing moved. Look again later, and less often.
                probing = false
                quietPatienceUs = min(20_000_000, quietPatienceUs * 2)
            }
            return
        }
        if probing {
            probing = false
            quietPatienceUs = 2_500_000
            logLine("video \(conn.id): capture had stopped reporting while the screen changed; restarted")
        }
        // A capture that has been reporting for a while is alive.
        if now &- startedAt > 1_500_000 { quietPatienceUs = 2_500_000 }
        if let shown = info[.displayTime] as? UInt64 {
            let nowTicks = mach_absolute_time()
            if nowTicks > shown {
                statCaptureDelayUs += Double(nowTicks - shown) * VideoSession.ticksToMicros
                statCaptureDelayN += 1
            }
        }
        accept(buffer)
    }

    /// A packet that is lost at the very end of a frame is only noticed by
    /// the system when its resend timer runs out, about 230 ms later (seen in
    /// the log of nearly every five seconds on screens with little going on:
    /// slowest answer 230 to 250 ms). A packet that arrives after the gap
    /// makes the other side report the gap at once, and the lost one is sent
    /// again within a round trip. So a frame that nothing follows gets two
    /// tiny messages behind it (viewers ignore them).
    private var framesSent: UInt32 = 0
    private func followUp() {
        framesSent &+= 1
        let mine = framesSent
        for delay in [6, 25] {
            queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                guard let self = self, !self.stopped, self.framesSent == mine else { return }
                self.conn.sendJSON(["t": "z"])
            }
        }
    }

    /// True if both hold the same picture, pixel for pixel.
    private static func samePicture(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(a) == CVPixelBufferGetPixelFormatType(b),
              CVPixelBufferGetPlaneCount(a) == CVPixelBufferGetPlaneCount(b),
              CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b),
              CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b) else { return false }
        guard CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let planes = max(1, CVPixelBufferGetPlaneCount(a))
        let planar = CVPixelBufferIsPlanar(a)
        for plane in 0..<planes {
            let rows = planar ? CVPixelBufferGetHeightOfPlane(a, plane) : CVPixelBufferGetHeight(a)
            let strideA = planar ? CVPixelBufferGetBytesPerRowOfPlane(a, plane) : CVPixelBufferGetBytesPerRow(a)
            let strideB = planar ? CVPixelBufferGetBytesPerRowOfPlane(b, plane) : CVPixelBufferGetBytesPerRow(b)
            guard let baseA = planar ? CVPixelBufferGetBaseAddressOfPlane(a, plane) : CVPixelBufferGetBaseAddress(a),
                  let baseB = planar ? CVPixelBufferGetBaseAddressOfPlane(b, plane) : CVPixelBufferGetBaseAddress(b) else { return false }
            // Both planes of this format hold one byte per pixel column
            // (luma, then the two colour samples side by side).
            let bytes = min(strideA, strideB, CVPixelBufferGetWidth(a))
            for row in 0..<rows where memcmp(baseA + row * strideA, baseB + row * strideB, bytes) != 0 { return false }
        }
        return true
    }

    private func accept(_ buffer: CVPixelBuffer) {
        let now = nowMicros()
        lastBuffer = buffer
        lastCaptureUs = now
        refineCount = 0
        statCaptured += 1
        logCaptured += 1
        windowCaptured += 1
        // The frame before this one was still waiting for the link: it is
        // never going to be shown.
        if pendingLatest && heldByLink { windowLost += 1; logHeld += 1 }
        setBoosted(false)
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
        // More than about 80 ms of picture still waiting to leave this Mac.
        if conn.pendingBytes > max(400_000, rateNow / 100) { return true }
        if clientDecodeQueue > 4 { return true }
        if everAcked {
            let outstanding = Int(seq &- ackedSeq)
            if outstanding > max(4, Int(fps * 0.06)) { return true }
            // The oldest frame not yet answered has been out longer than an
            // answer takes on an empty link, plus some room for the link's
            // ordinary unevenness: what was sent is queueing up somewhere.
            if outstanding > 0, outstanding < 256, answerBaseUs > 0 {
                let oldest = sentAtUs[Int((ackedSeq &+ 1) & 255)]
                let now = nowMicros()
                // (Out far longer than that: its answer got lost rather than
                // delayed, and the count above is the limit.)
                if oldest != 0, now > oldest {
                    let late = now - oldest
                    if late > answerBaseUs + lateRoomUs, late < answerBaseUs + 300_000 { return true }
                }
            }
        }
        return false
    }

    /// How much later than the fastest answer one may be before frames are
    /// held. On an even link 20 ms. A link (or a viewer) whose answers are
    /// uneven by nature gets one and a half times its usual lateness, or the
    /// hold would trip on every other frame (seen in a real session over
    /// Wi-Fi: fastest answer 6 ms, usual 25 to 35, and half the frames
    /// skipped). Never more than 50 ms: that is what the picture may then run
    /// behind on a link that truly carries too little.
    private var lateRoomUs: UInt64 {
        let usual = answerUsualUs > Double(answerBaseUs) ? answerUsualUs - Double(answerBaseUs) : 0
        return UInt64(min(50_000, max(20_000, usual * 1.5)))
    }

    private func noteAnswer(sentToAnswerUs d: UInt64, now: UInt64) {
        if d < answerBaseNextUs { answerBaseNextUs = d }
        if answerBaseUs == 0 || d < answerBaseUs { answerBaseUs = d }
        // The base is the lowest of the last five to ten seconds, so it follows
        // a link (or a viewer) that became slower for good.
        if now &- answerBaseSinceUs > 5_000_000 {
            if answerBaseNextUs != .max { answerBaseUs = answerBaseNextUs }
            answerBaseNextUs = .max
            answerBaseSinceUs = now
        }
        // Answers that are late beyond anything usual (the link stood still)
        // say nothing about what is usual.
        let sample = min(Double(d), Double(answerBaseUs) + 60_000)
        answerUsualUs = answerUsualUs == 0 ? sample : answerUsualUs + (sample - answerUsualUs) / 64
        logAnswerSumUs += d; logAnswerN += 1
        if d > logAnswerMaxUs { logAnswerMaxUs = d }
    }

    /// True for a display the pointer is not on, when there is more than one.
    private var unfocused: Bool {
        guard unfocusedCap > 0 else { return false }
        let focus = engine.input.focusedDisplay.get()
        if focus != 0 { return focus != options.displayID }
        // Until the pointer has moved, assume it is on the primary monitor.
        return !(engine.displays.spec(for: options.displayID)?.primary ?? true)
    }

    /// How many frames this display may have in the encoder at once.
    ///
    /// The encoder is one shared piece of hardware. A 1440p frame on its own
    /// is out in 5.6 ms, which is good for 120 a second. A second frame may
    /// start while the first is still in there: both then take 7.6 ms, and
    /// 208 a second fit. That only happens when the screen really changes
    /// that fast; typing and video never overlap. A third frame adds 4 ms for
    /// ten more frames a second, so it is never allowed. "Lowest delay" does
    /// not overlap at all.
    private var allowedDepth: Int { return options.lowLatency ? 1 : 2 }

    /// Encodes the newest captured frame if the encoder has room.
    private func trySubmit() {
        guard !stopped, let buffer = lastBuffer else { return }
        let now = nowMicros()
        let wait: Bool
        if unfocused {
            // A display the pointer is not on: at most 60 frames a second and
            // one frame in the encoder at a time. That costs the display in
            // use little (a 1080p frame is 3 ms of encoder), and a window
            // moving or a video playing there stays smooth. (It used to wait
            // for the encoder to be idle, down to 15 frames a second, and
            // with anything animating on the main display it never was:
            // measured 31 of 56 frames a second sent.)
            let sinceLast = Double(now &- lastSubmitUs)
            wait = inflight >= 1 || sinceLast < 1_000_000 / unfocusedCap * 0.9
        } else {
            wait = inflight >= allowedDepth
        }
        if wait {
            pendingLatest = true
            return
        }
        if congested() {
            pendingLatest = true
            statDropped += 1
            heldByLink = true
            return
        }
        pendingLatest = false
        heldByLink = false
        submit(buffer, captureUs: lastCaptureUs)
    }

    private func submit(_ buffer: CVPixelBuffer, captureUs: UInt64) {
        guard let encoder = encoder else { return }
        // A full picture at the sharpening rate would be enormous.
        if wantKey { setBoosted(false) }
        inflight += 1
        engine.encoderBusy.mutate { $0 += 1 }
        seq &+= 1
        let mySeq = seq
        sentAtUs[Int(mySeq & 255)] = 0
        let key = wantKey
        wantKey = false
        let submitted = nowMicros()
        lastSubmitUs = submitted
        // Real spacing up to a quarter of the top rate (so 60 fps video keeps
        // its full budget per frame), never more; a repeat of the same picture
        // counts as one frame.
        let frameUs = UInt64(1_000_000 / max(1, fps))
        let apart = captureUs > lastStampedCaptureUs ? captureUs - lastStampedCaptureUs : 0
        encoderClockUs += min(max(apart, frameUs), frameUs * 4)
        lastStampedCaptureUs = captureUs
        encoder.encode(buffer, ptsMicros: encoderClockUs, forceKey: key) { [weak self] data, isKey in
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
                    self.frameLeftEncoder()
                    self.followUp()
                    if self.firstSentUs == 0 { self.firstSentUs = finished }
                    self.sentAtUs[Int(mySeq & 255)] = finished
                    self.sentSize[Int(mySeq & 255)] = size
                    self.windowSent += 1
                    self.logSent += 1
                    self.logBytes += size
                    self.statSent += 1
                    self.statBytes += size
                    self.statEncodeUs += UInt64(encodeUs)
                    if self.pendingLatest { self.trySubmit() }
                }
            } else {
                self.queue.async {
                    self.frameLeftEncoder()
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

        fallBackIfUnseen(now: now)
        if pendingLatest || wantKey {
            trySubmit()
        } else if inflight == 0, lastBuffer != nil, refineCount < VideoSession.refineAfterUs.count,
                  now - lastCaptureUs > VideoSession.refineAfterUs[refineCount] {
            // The screen went still: encode the same picture again. Every
            // pass spends its bits on detail instead of motion, so text is
            // crisp within a fraction of a second.
            refineCount += 1
            // The first pass comes at the ordinary rate, so anything that
            // changes more than a few times a second never reaches the rest.
            // And only on a link that has had no trouble for a while: on a
            // slow one a big pass would be in the way when motion resumes.
            setBoosted(refineCount >= 2 && !compatible && rateNow >= targetBitrate
                       && now &- lastCongestedUs > 10_000_000)
            trySubmit()
        }

        // A viewer that has been silent this long is gone (its computer slept,
        // the cable was pulled): stop encoding for nobody.
        if now > lastHeard.get(), now - lastHeard.get() > 8_000_000 {
            logLine("video \(conn.id): viewer went silent; closing")
            conn.close()
            return
        }

        // ScreenCaptureKit usually reports on every refresh, also when
        // nothing on the screen moves. Silence can mean the capture died
        // without saying so (displays rearranged, lid closed, the Mac woke
        // up), so it is started again. But a display on which nothing at all
        // happens goes silent too, every few seconds. That used to cost a
        // full picture and a second of sharpening each time (measured on
        // three still screens: 70 MB in 50 seconds, in bursts of up to
        // 40 Mbit/s, for nothing). Now the viewer keeps its picture: the new
        // capture's first frame is compared with it and only sent if the
        // screen really changed, and the next look comes later each time.
        let changed = now - watchFromUs < 5_000_000
        let quietLimit: UInt64 = changed ? 1_200_000 : quietPatienceUs
        if stream != nil, !restarting, now - startedAt > 1_500_000, now - lastCallbackUs > quietLimit {
            if changed { logLine("video \(conn.id): capture went quiet; restarting") }
            restartCapture(probe: !changed)
        }

        // A display that never produced a first frame (fully static at
        // connect): grab one directly so the client is not left on black.
        // The same after a restart for silence, to have something to compare.
        if lastBuffer == nil || probing, !triedScreenshot, now - startedAt > 900_000 {
            triedScreenshot = true
            grabFirstFrame()
        }

        // Frames went out and for a second nothing came back: whatever was on
        // its way never reached the screen (the viewer skipped ahead, or
        // started its decoder again). Waiting for those acknowledgements
        // would freeze this display for good; begin again with a full picture.
        let lastSign = max(lastAckUs, lastSubmitUs)
        if everAcked, seq != ackedSeq, now > lastSign, now - lastSign > ackPatienceUs {
            ackedSeq = seq
            clientDecodeQueue = 0
            wantKey = true
            // A viewer that stays silent is asked less and less often.
            ackPatienceUs = min(8_000_000, ackPatienceUs * 2)
            trySubmit()
        }

        if tickCount % 5 == 0 { recoverBitrate(now) }
        if tickCount % 10 == 0 { judgeLink(now) }
        if now &- logSinceUs >= 5_000_000 { logLink(now) }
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
                    if self.stopped { return }
                    if self.probing, let last = self.lastBuffer {
                        self.probing = false
                        if VideoSession.samePicture(last, buffer) {
                            self.quietPatienceUs = min(20_000_000, self.quietPatienceUs * 2)
                            return
                        }
                        self.quietPatienceUs = 2_500_000
                    } else if self.lastBuffer != nil { return }
                    self.accept(buffer)
                }
            }
        }
    }

    /// A still picture is encoded again and again; given a far bigger budget
    /// each pass removes most of what compression left, down to a picture that
    /// can no longer be told from the Mac's own (measured on text: 45 dB
    /// while scrolling, 48 after one pass, 51 after five, 55 after twelve; at
    /// the ordinary rate it stalls at 48). About 2 MB over one second, once.
    private var stillBitrate: Int {
        return min(600_000_000, Int(Double(width * height) * 0.6 * 240))
    }

    private func setBoosted(_ on: Bool) {
        guard on != boosted else { return }
        boosted = on
        encoder?.setBitrate(on ? max(rateNow, stillBitrate) : rateNow)
    }

    /// Every 200 ms: did the link keep up?
    ///
    /// Two different things go wrong. A link that carries less than the
    /// picture needs keeps answering, but a good part of the frames never
    /// leave: then spend fewer bits, so more frames fit through. A link that
    /// stands still for a moment (Wi-Fi does that) answers nothing at all and
    /// then carries everything again: then holding the frames back is enough,
    /// and cutting the rate would only make the picture worse for seconds
    /// (measured with a quarter-second stall every two seconds: the rate sank
    /// from 119 to 16 Mbit/s and stayed there).
    private func judgeLink(_ now: UInt64) {
        let waiting = everAcked && seq != ackedSeq
        let stalled = windowAnswered == 0 && waiting && heldByLink
        let lossy = windowAnswered > 0 && windowCaptured >= 4 && windowLost * 4 > windowCaptured
        delivered[deliveredAt] = windowAnsweredBytes * 8 * 5
        deliveredAt = (deliveredAt + 1) % delivered.count
        windowSent = 0; windowCaptured = 0; windowLost = 0; windowAnswered = 0; windowAnsweredBytes = 0
        lossyWindows = lossy ? lossyWindows + 1 : 0
        stalledWindows = stalled ? stalledWindows + 1 : 0
        // Twice in a row: the windows a stall begins and ends in look lossy too.
        guard lossyWindows >= 2 || stalledWindows >= 3, let encoder = encoder else { return }
        // The first cut of a bad spell remembers where the link choked.
        if now &- lastCongestedUs > 1_500_000 { ceiling = rateNow }
        lastCongestedUs = now
        // Never far below what demonstrably got through in the last second.
        let carried = Int(Double(delivered.max() ?? 0) * 0.7)
        let next = max(4_000_000, min(rateNow, max(Int(Double(rateNow) * 0.8), carried)))
        guard next != rateNow else { return }
        rateNow = next
        logCuts += 1
        boosted = false
        encoder.setBitrate(rateNow)
    }

    /// Back up after a moment without trouble: quickly to just under the rate
    /// that choked, carefully beyond it. A hiccup (the link stood still for a
    /// moment, then carried everything again) is over within a second; a link
    /// that really carries less keeps the rate just under what it carries.
    /// On a healthy network none of this ever moves.
    private func recoverBitrate(_ now: UInt64) {
        guard let encoder = encoder, rateNow < targetBitrate,
              now &- lastCongestedUs > 400_000 else { return }
        if ceiling == 0 || now &- lastCongestedUs > 6_000_000 { ceiling = targetBitrate }
        let near = Int(Double(ceiling) * 0.85)
        let next = rateNow < near
            ? min(near, Int(Double(rateNow) * 1.08) + 1)
            : Int(Double(rateNow) * 1.005) + 1
        rateNow = min(targetBitrate, next)
        if !boosted { encoder.setBitrate(rateNow) }
    }

    /// A line every five seconds while the picture moves, so a session that
    /// felt slow can be looked into afterwards.
    private func logLink(_ now: UInt64) {
        let seconds = Double(now &- logSinceUs) / 1_000_000
        if logSinceUs != 0, logSent >= 25, seconds > 0 {
            let answer = logAnswerN > 0 ? Double(logAnswerSumUs) / Double(logAnswerN) / 1000 : 0
            var line = String(format: "video %d (%dx%d): %.0f of %.0f frames/s sent, %.1f Mbit/s (aiming at %.0f of %.0f), answered after %.0f ms (fastest %.0f, usual %.0f, slowest %.0f), %d frames skipped for the link, %d rate cuts",
                              conn.id, width, height, Double(logSent) / seconds, Double(logCaptured) / seconds,
                              Double(logBytes) * 8 / seconds / 1_000_000, Double(rateNow) / 1_000_000,
                              Double(targetBitrate) / 1_000_000, answer, Double(answerBaseUs) / 1000, answerUsualUs / 1000,
                              Double(logAnswerMaxUs) / 1000, logHeld, logCuts)
            if unfocusedCap > 0 { line += unfocused ? ", pointer elsewhere" : ", pointer here" }
            if viewerDelayMs > 0 {
                line += String(format: "; viewer: %.0f ms behind, round trip %.1f ms", viewerDelayMs, viewerRttMs)
                if viewerDecodeMs > 0 { line += String(format: ", decodes and shows in %.1f ms", viewerDecodeMs) }
            }
            logLine(line)
        }
        logSinceUs = now
        logSent = 0; logCaptured = 0; logBytes = 0; logHeld = 0; logCuts = 0
        logAnswerSumUs = 0; logAnswerMaxUs = 0; logAnswerN = 0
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
            "cdl": statCaptureDelayN > 0 ? (statCaptureDelayUs / Double(statCaptureDelayN) / 100).rounded() / 10 : 0,
            "drop": statDropped,
            "mbps": (Double(statBytes) * 8 / seconds / 1_000_000 * 10).rounded() / 10,
            "enc": statSent > 0 ? Double(statEncodeUs) / Double(statSent) / 1000 : 0,
            "target": Double(rateNow) / 1_000_000,
            "rate": fps,
        ]
        conn.sendJSON(message)
        statCaptured = 0; statCallbacks = 0; statCaptureDelayUs = 0; statCaptureDelayN = 0; statSent = 0; statDropped = 0; statBytes = 0; statEncodeUs = 0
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
            let arrived = nowMicros()
            queue.async { [weak self] in
                guard let self = self else { return }
                let sent = self.sentAtUs[Int(s & 255)]
                if sent != 0, arrived > sent, self.seq &- s < 256 {
                    self.noteAnswer(sentToAnswerUs: arrived - sent, now: arrived)
                    self.windowAnswered += 1
                    self.windowAnsweredBytes += self.sentSize[Int(s & 255)]
                }
                // Only ever forwards: a late acknowledgement of an older frame
                // must not make newer ones look unseen.
                if !self.everAcked || Int32(bitPattern: s &- self.ackedSeq) > 0 { self.ackedSeq = s }
                self.everAcked = true
                self.clientDecodeQueue = q
                self.lastAckUs = nowMicros()
                self.ackPatienceUs = 1_000_000
                if self.pendingLatest { self.trySubmit() }
            }
        case "key":
            queue.async { [weak self] in
                guard let self = self else { return }
                // The viewer threw away what it had and waits for a full
                // picture: nothing sent before this will be acknowledged.
                self.ackedSeq = self.seq
                self.clientDecodeQueue = 0
                self.lastAckUs = nowMicros()
                self.wantKey = true
                self.trySubmit()
            }
        case "k":
            // Says nothing. The viewer sends it many times a second so that
            // this connection never counts as idle (see the viewer).
            break
        case "vs":
            // What the viewer itself measures, for the log.
            let delay = m.double("d") ?? 0, rtt = m.double("r") ?? 0, decode = m.double("dec") ?? 0
            queue.async { [weak self] in
                self?.viewerDelayMs = delay; self?.viewerRttMs = rtt; self?.viewerDecodeMs = decode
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
            rateNow = targetBitrate
            boosted = false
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
