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
///
/// While the client's microphone is arriving, that device is also made the
/// Mac's input, so apps that listen to "the microphone" hear the client
/// without anybody choosing a device; the Mac's own choice returns afterwards.
final class MicPlayer {
    private let queue = DispatchQueue(label: "warp.mic", qos: .userInteractive)
    /// A plain output unit tied to the one device. (AVAudioEngine silently
    /// moves to the Mac's speakers whenever the default devices change, which
    /// is exactly what happens when ours becomes the Mac's input.)
    private var unit: AudioUnit?
    private let ring = MicRing()
    private let target = Atomic<(id: AudioDeviceID, name: String)?>(nil)
    private static let loopbackNames = ["warp microphone", "blackhole", "loopback", "vb-cable", "soundflower"]

    /// The input the Mac was using before ours stood in for it.
    private var previousInput: AudioDeviceID = 0
    private var standingIn: AudioDeviceID = 0
    private static let savedInputKey = "inputBeforeClientMicrophone"

    init() {
        target.set(MicPlayer.findLoopbackDevice())
        // A previous run that ended abruptly may have left our device as the
        // Mac's input: give the Mac its own microphone back.
        if let uid = UserDefaults.standard.string(forKey: MicPlayer.savedInputKey) {
            UserDefaults.standard.removeObject(forKey: MicPlayer.savedInputKey)
            if let device = target.get(), MicPlayer.defaultInput() == device.id,
               let previous = MicPlayer.device(uid: uid) {
                MicPlayer.setDefaultInput(previous)
            }
        }
    }

    var targetName: String? { return target.get()?.name }

    func play(_ data: Data) {
        guard target.get() != nil, data.count > 4 else { return }
        queue.async { [weak self] in self?.enqueue(data) }
    }

    private func enqueue(_ data: Data) {
        guard let device = target.get() else { return }
        if unit == nil {
            // After a failure, try again once a second rather than per packet.
            let now = Date.timeIntervalSinceReferenceDate
            guard now >= retryAt else { return }
            if !announced {
                // macOS may want the user's say before the app touches sound
                // input devices; the app asks for it when this arrives.
                announced = true
                emit(["ev": "mic-arriving"])
            }
            if let problem = start(device: device.id) {
                retryAt = now + 1
                if problem != lastProblem {
                    lastProblem = problem
                    logLine("microphone: cannot play into \(device.name): \(problem)")
                }
                return
            }
            lastProblem = ""
        }
        ring.push(data)
    }

    private var retryAt: TimeInterval = 0
    private var lastProblem = ""
    private var announced = false
    /// Returns nil when the player runs, otherwise what went wrong.
    private func start(device: AudioDeviceID) -> String? {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { return "no output unit" }
        var created: AudioUnit?
        guard AudioComponentInstanceNew(component, &created) == noErr, let u = created else { return "no output unit" }

        func fail(_ what: String, _ status: OSStatus) -> String {
            AudioComponentInstanceDispose(u)
            return "\(what) (\(status))"
        }
        var id = device
        var status = AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { return fail("the device refused", status) }

        // What we hand over: 48 kHz, two identical channels. The unit converts
        // to whatever the device itself runs at.
        var format = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
            mBitsPerChannel: 32, mReserved: 0)
        status = AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                      &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard status == noErr else { return fail("the format was refused", status) }

        var callback = AURenderCallbackStruct(
            inputProc: { context, _, _, _, frames, data in
                guard let data = data else { return noErr }
                let ring = Unmanaged<MicRing>.fromOpaque(context).takeUnretainedValue()
                let buffers = UnsafeMutableAudioBufferListPointer(data)
                guard let first = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                ring.pull(into: first, frames: Int(frames))
                for i in 1..<max(1, buffers.count) {
                    if let other = buffers[i].mData { memcpy(other, first, Int(frames) * MemoryLayout<Float>.size) }
                }
                return noErr
            },
            inputProcRefCon: Unmanaged.passUnretained(ring).toOpaque())
        status = AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                      &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else { return fail("no render callback", status) }
        status = AudioUnitInitialize(u)
        guard status == noErr else { return fail("could not prepare the device", status) }
        ring.clear()
        status = AudioOutputUnitStart(u)
        guard status == noErr else {
            AudioUnitUninitialize(u)
            return fail("could not start the device", status)
        }
        unit = u
        standIn(device)
        return nil
    }

    private func tearDown() {
        guard let u = unit else { return }
        unit = nil
        AudioOutputUnitStop(u)
        AudioUnitUninitialize(u)
        AudioComponentInstanceDispose(u)
        ring.clear()
    }

    func stop() {
        queue.async { [weak self] in
            self?.tearDown()
            self?.standDown()
            self?.announced = false
            // A packet still on its way must not start everything again.
            self?.retryAt = Date.timeIntervalSinceReferenceDate + 0.5
        }
    }

    /// For the moment the engine exits: give the Mac its input back right now.
    func restoreInput() {
        queue.sync { standDown() }
    }

    private func standIn(_ device: AudioDeviceID) {
        guard standingIn == 0, let current = MicPlayer.defaultInput(), current != device else { return }
        guard MicPlayer.setDefaultInput(device) else { return }
        previousInput = current
        standingIn = device
        if let uid = MicPlayer.uid(of: current) {
            UserDefaults.standard.set(uid, forKey: MicPlayer.savedInputKey)
        }
        logLine("microphone: the Mac now listens to the client")
    }

    private func standDown() {
        guard standingIn != 0 else { return }
        // Only undo our own change: if someone picked another input meanwhile, it stays.
        if MicPlayer.defaultInput() == standingIn { MicPlayer.setDefaultInput(previousInput) }
        standingIn = 0
        previousInput = 0
        UserDefaults.standard.removeObject(forKey: MicPlayer.savedInputKey)
    }

    private static var defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static func defaultInput() -> AudioDeviceID? {
        var device: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defaultInputAddress,
                                         0, nil, &size, &device) == noErr, device != 0 else { return nil }
        return device
    }

    @discardableResult
    private static func setDefaultInput(_ device: AudioDeviceID) -> Bool {
        var id = device
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defaultInputAddress, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &id) == noErr
    }

    private static func uid(of device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &uid) {
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, $0)
        }
        return status == noErr ? uid as String : nil
    }

    private static func device(uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var name = uid as CFString
        var device: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &name) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return status == noErr && device != 0 ? device : nil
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

/// The client's microphone on its way to the device: a short queue that the
/// network fills and the sound device empties.
final class MicRing {
    private var lock = os_unfair_lock()
    private var samples = [Float](repeating: 0, count: 48000)
    private var read = 0
    private var count = 0
    private var primed = false

    /// `data`: 4 header bytes, then 16-bit mono samples at 48 kHz.
    func push(_ data: Data) {
        let frames = (data.count - 4) / 2
        guard frames > 0 else { return }
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        // More than 200 ms waiting: drop the oldest rather than talk late.
        if count + frames > 9600 {
            let drop = min(count, count + frames - 2880)
            read = (read + drop) % samples.count
            count -= drop
        }
        var write = (read + count) % samples.count
        data.withUnsafeBytes { raw in
            for i in 0..<frames {
                let v = raw.loadUnaligned(fromByteOffset: 4 + i * 2, as: Int16.self)
                samples[write] = Float(Int16(littleEndian: v)) / 32768
                write = (write + 1) % samples.count
            }
        }
        count += frames
    }

    /// Called by the sound device; fills with silence while there is too little.
    func pull(into out: UnsafeMutablePointer<Float>, frames: Int) {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        // Start once 40 ms is waiting, so uneven arrival does not make gaps.
        if !primed {
            if count < 1920 { for i in 0..<frames { out[i] = 0 }; return }
            primed = true
        }
        let take = min(frames, count)
        for i in 0..<take {
            out[i] = samples[read]
            read = (read + 1) % samples.count
        }
        count -= take
        if take < frames {
            for i in take..<frames { out[i] = 0 }
            primed = false
        }
    }

    func clear() {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        read = 0; count = 0; primed = false
    }
}
