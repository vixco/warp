// System audio without any third-party driver: ScreenCaptureKit hands us the
// Mac's mixed output as PCM, which goes to the client uncompressed. On a LAN
// 48 kHz stereo is 1.5 Mbit/s: no codec means no codec latency and no CPU.
//
// The client's microphone comes back the same way and is played into an audio
// device on the Mac (see MicPlayer).

import Foundation
import ScreenCaptureKit
import CoreMedia
import AVFoundation
import CoreAudio

final class AudioHub: NSObject, SCStreamOutput, SCStreamDelegate {
    private let queue = DispatchQueue(label: "warp.audio", qos: .userInteractive)
    private var stream: SCStream?
    private var listeners: [Int: ClientConnection] = [:]
    private var seq: UInt32 = 0
    private var starting = false
    let mic = MicPlayer()

    /// Silence the Mac's own speakers while its sound plays on the client.
    /// (Capture is unaffected: it taps the audio before the output device.)
    let muteHostOutput = Atomic<Bool>(true)
    private var mutedDevice: AudioDeviceID = 0
    private let muteLock = NSLock()

    func add(_ conn: ClientConnection) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.listeners[conn.id] = conn
            conn.sendJSON(["t": "audio-ready", "rate": 48000, "channels": 2,
                           "mic": self.mic.targetName ?? NSNull()])
            self.ensureRunning()
            if self.muteHostOutput.get() { self.setHostMuted(true) }
        }
    }

    /// Mutes the default output device, or undoes exactly that. A device the
    /// user had already muted is left alone both ways.
    func setHostMuted(_ muted: Bool) {
        muteLock.lock(); defer { muteLock.unlock() }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<UInt32>.size)
        if muted {
            guard mutedDevice == 0 else { return }
            var device: AudioDeviceID = 0
            var deviceSize = UInt32(MemoryLayout<AudioDeviceID>.size)
            var deviceAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &deviceAddress,
                                             0, nil, &deviceSize, &device) == noErr,
                  device != 0, AudioObjectHasProperty(device, &address) else { return }
            var current: UInt32 = 0
            guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &current) == noErr,
                  current == 0 else { return }
            var on: UInt32 = 1
            if AudioObjectSetPropertyData(device, &address, 0, nil, size, &on) == noErr {
                mutedDevice = device
            }
        } else if mutedDevice != 0 {
            var off: UInt32 = 0
            AudioObjectSetPropertyData(mutedDevice, &address, 0, nil, size, &off)
            mutedDevice = 0
        }
    }

    func remove(_ conn: ClientConnection) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.listeners[conn.id] = nil
            if self.listeners.isEmpty {
                self.stopStream()
                self.mic.stop()
                self.setHostMuted(false)
            }
        }
    }

    func handleMic(_ data: Data) {
        mic.play(data)
    }

    private func ensureRunning() {
        guard stream == nil, !starting, !listeners.isEmpty else { return }
        starting = true
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, _ in
            guard let self = self else { return }
            self.queue.async {
                self.starting = false
                guard !self.listeners.isEmpty, self.stream == nil else { return }
                // Prefer a display that stays when the lid closes.
                let candidates = content?.displays ?? []
                guard let display = candidates.first(where: { CGDisplayIsBuiltin($0.displayID) == 0 })
                        ?? candidates.first else {
                    self.queue.asyncAfter(deadline: .now() + 1) { self.ensureRunning() }
                    return
                }
                self.startStream(display: display)
            }
        }
    }

    private func startStream(display: SCDisplay) {
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        // Never feed the client's own microphone back to it.
        config.excludesCurrentProcessAudio = true
        // Audio only: keep the mandatory video side as small and slow as possible.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        } catch {
            logLine("audio: \(error.localizedDescription)")
            return
        }
        stream = s
        s.startCapture { [weak self] error in
            guard let self = self, let error = error else { return }
            self.queue.async {
                logLine("audio: start failed: \(error.localizedDescription)")
                self.stream = nil
                self.queue.asyncAfter(deadline: .now() + 2) { self.ensureRunning() }
            }
        }
    }

    /// The display the capture was attached to may be gone: attach again.
    func displaysChanged() {
        queue.async { [weak self] in
            guard let self = self, self.stream != nil else { return }
            self.stopStream()
            self.queue.asyncAfter(deadline: .now() + 0.2) { self.ensureRunning() }
        }
    }

    private func stopStream() {
        stream?.stopCapture { _ in }
        stream = nil
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Usually the display this stream was attached to went away (a virtual
        // display was removed). Re-attach to whatever display exists now.
        queue.async { [weak self] in
            guard let self = self, stream === self.stream else { return }
            self.stream = nil
            self.queue.asyncAfter(deadline: .now() + 0.5) { self.ensureRunning() }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .audio, !listeners.isEmpty,
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return }

        var packet = Data(count: 8 + frames * 4)
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let interleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let channels = Int(asbd.mChannelsPerFrame)
        guard isFloat, asbd.mBitsPerChannel == 32, channels >= 1 else { return }

        var ok = false
        try? sampleBuffer.withAudioBufferList { list, _ in
            packet.withUnsafeMutableBytes { raw in
                guard let out = raw.baseAddress?.advanced(by: 8).assumingMemoryBound(to: Int16.self) else { return }
                func sample(_ v: Float) -> Int16 {
                    return Int16(max(-32768, min(32767, (v * 32767).rounded())))
                }
                if interleaved, let data = list.first?.mData?.assumingMemoryBound(to: Float.self) {
                    for i in 0..<frames {
                        let l = data[i * channels]
                        let r = channels > 1 ? data[i * channels + 1] : l
                        out[i * 2] = sample(l)
                        out[i * 2 + 1] = sample(r)
                    }
                    ok = true
                } else if list.count >= 1, let left = list[0].mData?.assumingMemoryBound(to: Float.self) {
                    let right = list.count > 1
                        ? list[1].mData?.assumingMemoryBound(to: Float.self) ?? left
                        : left
                    for i in 0..<frames {
                        out[i * 2] = sample(left[i])
                        out[i * 2 + 1] = sample(right[i])
                    }
                    ok = true
                }
            }
        }
        guard ok else { return }

        seq &+= 1
        let s = seq
        packet.withUnsafeMutableBytes { raw in
            raw[0] = 2
            raw.storeBytes(of: s.littleEndian, toByteOffset: 4, as: UInt32.self)
        }
        for conn in listeners.values where conn.pendingBytes < 400_000 {
            conn.sendBinary(packet)
        }
    }
}

/// Plays the client's microphone into an audio device on the Mac.
///
/// To appear as a microphone inside Mac apps the sound has to arrive at a
/// virtual INPUT device, which macOS only allows through an installed audio
/// driver. If such a loopback device exists it is used automatically;
/// otherwise the microphone stream is simply not played (playing it out of the
/// Mac's speakers would help nobody).
final class MicPlayer {
    private let queue = DispatchQueue(label: "warp.mic", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                       channels: 1, interleaved: false)!
    private var queued = 0
    private let target = Atomic<(id: AudioDeviceID, name: String)?>(nil)
    private static let loopbackNames = ["warp microphone", "blackhole", "loopback", "vb-cable", "soundflower"]

    init() { target.set(MicPlayer.findLoopbackDevice()) }

    var targetName: String? { return target.get()?.name }

    func play(_ data: Data) {
        guard target.get() != nil, data.count > 4 else { return }
        queue.async { [weak self] in self?.enqueue(data) }
    }

    private func enqueue(_ data: Data) {
        guard let device = target.get() else { return }
        if engine == nil && !start(device: device.id) { return }
        guard let player = player else { return }
        // Bound the backlog: a late burst is dropped rather than played late.
        if queued > 6 { return }
        let frames = (data.count - 4) / 2
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let out = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { raw in
            for i in 0..<frames {
                let v = raw.loadUnaligned(fromByteOffset: 4 + i * 2, as: Int16.self)
                out[i] = Float(Int16(littleEndian: v)) / 32768
            }
        }
        queued += 1
        player.scheduleBuffer(buffer) { [weak self] in
            self?.queue.async { self?.queued -= 1 }
        }
    }

    private func start(device: AudioDeviceID) -> Bool {
        let e = AVAudioEngine()
        let p = AVAudioPlayerNode()
        guard let unit = e.outputNode.audioUnit else { return false }
        var id = device
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                          kAudioUnitScope_Global, 0, &id,
                                          UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { return false }
        e.attach(p)
        e.connect(p, to: e.mainMixerNode, format: format)
        do { try e.start() } catch { return false }
        p.play()
        engine = e
        player = p
        queued = 0
        return true
    }

    func stop() {
        queue.async { [weak self] in
            self?.player?.stop()
            self?.engine?.stop()
            self?.player = nil
            self?.engine = nil
            self?.queued = 0
        }
    }

    private static func findLoopbackDevice() -> (id: AudioDeviceID, name: String)? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return nil }

        for id in ids {
            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var name: CFString = "" as CFString
            var nameSize = UInt32(MemoryLayout<CFString>.size)
            let status = withUnsafeMutablePointer(to: &name) {
                AudioObjectGetPropertyData(id, &nameAddress, 0, nil, &nameSize, $0)
            }
            guard status == noErr else { continue }
            let text = name as String
            let lower = text.lowercased()
            guard loopbackNames.contains(where: { lower.contains($0) }) else { continue }

            // It must accept output (we play into it).
            var streamAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain)
            var streamSize: UInt32 = 0
            if AudioObjectGetPropertyDataSize(id, &streamAddress, 0, nil, &streamSize) == noErr, streamSize > 0 {
                return (id, text)
            }
        }
        return nil
    }
}
