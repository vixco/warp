// Hardware video encoder (VideoToolbox) tuned for an interactive desktop.
//
// Measured on an M4 MacBook Air: the HEVC hardware encoder in real-time mode
// with frame reordering off and NO expected-frame-rate hint takes ~5 ms per
// 2560x1440 frame up to ~200 fps and ~3 ms per 1920x1080 frame at 240 fps.
// Apple's "low-latency rate control" mode is slower here (one frame at a time,
// ~8.5 ms each), so it is deliberately not used.

import Foundation
import VideoToolbox
import CoreMedia

/// Bytes reserved at the front of every encoded frame for the wire header.
let frameHeaderSize = 24

final class Encoder {
    private var session: VTCompressionSession?
    let hevc: Bool
    let width: Int
    let height: Int
    private(set) var bitrate: Int

    init?(width: Int, height: Int, hevc: Bool, bitrate: Int, fps: Double, compatible: Bool = false) {
        self.width = width
        self.height = height
        self.hevc = hevc
        self.bitrate = bitrate

        // The ordinary real-time rate control, on purpose: Apple's low-latency
        // rate control needs 9.6 ms per 1440p frame and stops at 103 fps.
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let s = created else {
            logLine("encoder: create failed (\(status))")
            return nil
        }
        session = s

        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel,
            hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        // One key frame at the start; afterwards only when the client asks.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 1_000_000 as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 86_400 as CFNumber)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        // The encoder picks how thorough it is from the frame rate it is told
        // to expect, not from the frames it gets. Told nothing, it takes 15 ms
        // for a 1440p frame. Told 240 and to favour speed, it takes 5.6 ms
        // (7.6 ms with two frames overlapping, 208 fps). It then needs more
        // bits for the same sharpness, which FrameRatePolicy.bitrate gives it,
        // and it marks the stream "high tier". `compatible` leaves all of that
        // out: the slower stream every viewer has been shown to decode.
        if !compatible {
            set(kVTCompressionPropertyKey_ExpectedFrameRate, 240 as CFNumber)
            set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue, optional: true)
        }
        if #available(macOS 15.0, *) {
            set(kVTCompressionPropertyKey_MaximumRealTimeFrameRate, fps as CFNumber, optional: true)
        }
        // Tag the stream as BT.709 so the decoder does not guess a matrix.
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if !hevc {
            set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC, optional: true)
        }
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    private func set(_ key: CFString, _ value: CFTypeRef, optional: Bool = false) {
        guard let s = session else { return }
        let status = VTSessionSetProperty(s, key: key, value: value)
        if status != noErr && !optional {
            logLine("encoder: \(key) rejected (\(status))")
        }
    }

    func setBitrate(_ bps: Int) {
        guard bps != bitrate else { return }
        bitrate = bps
        set(kVTCompressionPropertyKey_AverageBitRate, bps as CFNumber)
    }

    /// Encodes one frame. `done` receives the Annex-B bitstream with
    /// `frameHeaderSize` zero bytes reserved in front, or nil on failure.
    /// Called on a VideoToolbox thread, in submission order.
    func encode(_ pixelBuffer: CVPixelBuffer, ptsMicros: UInt64, forceKey: Bool,
                done: @escaping (_ data: Data?, _ isKey: Bool) -> Void) {
        guard let s = session else { done(nil, false); return }
        let props: CFDictionary? = forceKey
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil
        let pts = CMTime(value: CMTimeValue(ptsMicros), timescale: 1_000_000)
        let isHEVC = hevc
        let status = VTCompressionSessionEncodeFrame(
            s, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample = sample,
                  let packed = Encoder.annexB(from: sample, hevc: isHEVC) else {
                done(nil, false)
                return
            }
            done(packed.data, packed.isKey)
        }
        if status != noErr { done(nil, false) }
    }

    func invalidate() {
        if let s = session {
            VTCompressionSessionInvalidate(s)
            session = nil
        }
    }

    deinit { invalidate() }

    // MARK: - Bitstream packing

    /// VideoToolbox emits length-prefixed NAL units with the parameter sets out
    /// of band; the client's decoder takes Annex-B with them in band.
    private static func annexB(from sample: CMSampleBuffer, hevc: Bool) -> (data: Data, isKey: Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 4 else { return nil }

        var isKey = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first,
            let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }

        var out = Data(count: frameHeaderSize)
        out.reserveCapacity(frameHeaderSize + length + 256)
        let startCode: [UInt8] = [0, 0, 0, 1]

        if isKey, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            if hevc {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            } else {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            }
            for i in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = hevc
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if status == noErr, let p = pointer, size > 0 {
                    out.append(contentsOf: startCode)
                    out.append(p, count: size)
                }
            }
        }

        let payloadStart = out.count
        out.count = payloadStart + length
        let copied: OSStatus = out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length,
                                              destination: base + payloadStart)
        }
        guard copied == noErr else { return nil }

        // Rewrite each 4-byte big-endian length prefix into a start code.
        out.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = payloadStart
            let end = payloadStart + length
            while offset + 4 <= end {
                let n = Int(base[offset]) << 24 | Int(base[offset + 1]) << 16
                    | Int(base[offset + 2]) << 8 | Int(base[offset + 3])
                base[offset] = 0; base[offset + 1] = 0; base[offset + 2] = 0; base[offset + 3] = 1
                if n <= 0 { break }
                offset += 4 + n
            }
        }
        return (out, isKey)
    }
}

/// How many frames per second a display may be streamed at.
///
/// The Mac has ONE hardware encode engine shared by every stream, saturating
/// around 830 megapixels per second. Running a display right at that limit
/// queues frames and adds latency, so a display whose native rate would exceed
/// the budget is streamed at an even divisor of it (240 -> 120): an even
/// divisor keeps frame pacing perfectly regular on the client's panel.
enum FrameRatePolicy {
    /// What the hardware encoder of an M4 sustains in megapixels per second
    /// with frames overlapping (1440p at a little over 200 fps).
    static let pixelBudgetPerSecond = 900_000_000.0

    /// The display's own refresh rate when the encoder can keep up with it,
    /// otherwise an even fraction of it so frames stay evenly paced.
    static func rate(width: Int, height: Int, nativeHz: Double) -> Double {
        let hz = min(max(24, nativeHz), 240)
        let pixels = Double(width * height)
        for divisor in [1.0, 2.0, 3.0, 4.0] {
            let candidate = hz / divisor
            if pixels * candidate <= pixelBudgetPerSecond { return candidate }
        }
        return max(30, pixelBudgetPerSecond / pixels)
    }

    /// The bitrate the encoder may use while the whole picture moves; a
    /// quiet desktop uses a fraction of it. Measured with dense text
    /// scrolling at 1440p and 120 fps: 0.10 bits per pixel gives 37 dB
    /// (soft), 0.20 gives 43 dB, 0.27 gives 45 dB, and once the picture
    /// stands still it settles near 48 dB. `quality` scales it.
    ///
    /// `compatible` gives the figures Warp used before, for a viewer whose
    /// decoder turns out not to take the faster, sharper stream.
    static func bitrate(width: Int, height: Int, fps: Double, hevc: Bool, quality: Double,
                        compatible: Bool = false) -> Int {
        let pixelRate = Double(width * height) * min(fps, 120)
        if compatible {
            return Int(min(max(pixelRate * (hevc ? 0.10 : 0.17) * quality, 12_000_000), 56_000_000))
        }
        return Int(min(max(pixelRate * (hevc ? 0.27 : 0.42) * quality, 24_000_000), 200_000_000))
    }
}
