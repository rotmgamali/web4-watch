import CoreVideo
import Foundation
import VideoToolbox

/// Cuts, scales and presses one picture at a time (H.264 Baseline, no reordering, no waiting). Used on one queue only;
/// `pressed` comes on that same queue. A picture lives in memory until the next one and is never written anywhere.
final class ScreenPress {
    struct Out { var bytes: Data; var time: Double; var key: Bool; var turn: Int }
    var pressed: ((_ out: Out?, _ needsKey: Bool) -> Void)?   // nil: the presser gave nothing for this one
    private let queue: DispatchQueue
    private(set) var inside = 0   // handed to the presser and not back yet; none are once the presser is dropped
    private(set) var run = 0      // which presser: a picture that comes back from one already dropped is nobody's
    var kbps = 200 { didSet { if kbps != oldValue { rate() } } }
    private var mover: VTPixelTransferSession?
    private var encoder: VTCompressionSession?
    private var pool: CVPixelBufferPool?
    private var width = 0, height = 0, clock = 0.0
    private(set) var last: CVPixelBuffer?   // what the lens was last sent, to tell a resting screen

    init(queue: DispatchQueue) { self.queue = queue }

    /// The lens-sized picture, or nil if the phone cannot make one.
    func scale(_ screen: CVPixelBuffer, size: ScreenSize, turn: Int, shrink: Double = 1) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(screen), h = CVPixelBufferGetHeight(screen)
        let crop = ScreenPlan.crop(width: w, height: h, turn: turn), to = ScreenPlan.target(crop, size: size, turn: turn, shrink: shrink)
        if to.width != width || to.height != height { remake(to.width, to.height) }
        if mover == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &mover)
            if let mover { VTSessionSetProperty(mover, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_CropSourceToCleanAperture) }
        }
        guard let mover, let pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out else { return nil }
        // the clean aperture is counted from the middle of the picture
        let aperture: [CFString: Any] = [kCVImageBufferCleanApertureWidthKey: crop.width, kCVImageBufferCleanApertureHeightKey: crop.height,
                                         kCVImageBufferCleanApertureHorizontalOffsetKey: crop.midX - Double(w) / 2,
                                         kCVImageBufferCleanApertureVerticalOffsetKey: crop.midY - Double(h) / 2]
        CVBufferSetAttachment(screen, kCVImageBufferCleanApertureKey, aperture as CFDictionary, .shouldNotPropagate)
        return VTPixelTransferSessionTransferImage(mover, from: screen, to: out) == noErr ? out : nil
    }

    /// Is this the very picture the lens has?
    func same(_ a: CVPixelBuffer) -> Bool {
        guard let b = last, CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b) else { return false }
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        for p in 0..<CVPixelBufferGetPlaneCount(a) {
            guard let x = CVPixelBufferGetBaseAddressOfPlane(a, p), let y = CVPixelBufferGetBaseAddressOfPlane(b, p) else { return false }
            let ax = CVPixelBufferGetBytesPerRowOfPlane(a, p), bx = CVPixelBufferGetBytesPerRowOfPlane(b, p)
            let n = CVPixelBufferGetWidthOfPlane(a, p) * (p == 0 ? 1 : 2)   // the second plane holds two bytes a point
            for r in 0..<CVPixelBufferGetHeightOfPlane(a, p) where memcmp(x + r * ax, y + r * bx, n) != 0 { return false }
        }
        return true
    }

    /// The presser spends its bits by its own clock, `gap` ms on from the last picture. A picture that had to wait for the road is
    /// still one of thirty: given the real gap it would be made larger, wait longer, and the pictures would thin out to a few a second.
    func press(_ picture: CVPixelBuffer, time: Double, key: Bool, turn: Int, gap: Double = 1000 / 30) -> Bool {
        guard let encoder else { return false }
        clock += gap
        last = picture
        let options = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let r = VTCompressionSessionEncodeFrame(encoder, imageBuffer: picture, presentationTimeStamp: CMTime(value: Int64(clock * 1000), timescale: 1_000_000),
                                                duration: .invalid, frameProperties: options, infoFlagsOut: nil) { [weak self, queue, run] status, _, sample in
            let out = status == noErr ? sample.flatMap { ScreenPress.unpack($0, time: time, turn: turn) } : nil
            queue.async { self?.back(out, broken: status != noErr, needsKey: out == nil && (key || sample != nil), run: run) }
        }
        if r == noErr { inside += 1 } else { drop() }   // iOS took the presser away: the next picture gets a new one
        return r == noErr
    }

    /// One picture back from the presser: pressed, passed over to keep the rate (nil, and nothing leans on it), or lost with the presser.
    func back(_ out: Out?, broken: Bool, needsKey: Bool, run: Int) {
        guard run == self.run else { return }
        inside -= 1
        if broken { drop() }
        pressed?(out, needsKey || broken)
    }

    private static func unpack(_ s: CMSampleBuffer, time: Double, turn: Int) -> Out? {
        guard CMSampleBufferDataIsReady(s), let block = CMSampleBufferGetDataBuffer(s) else { return nil }
        var raw = Data(count: CMBlockBufferGetDataLength(block))
        let n = raw.count
        guard n > 0, raw.withUnsafeMutableBytes({ CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n, destination: $0.baseAddress!) }) == noErr else { return nil }
        let info = (CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: false) as? [[CFString: Any]])?.first
        let key = !(info?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var sets: [Data] = []
        if key, let f = CMSampleBufferGetFormatDescription(s) {
            for i in 0..<2 {   // the lens needs both sets in front of every key picture
                var p: UnsafePointer<UInt8>?, size = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &size,
                                                                         parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p else { return nil }
                sets.append(Data(bytes: p, count: size))
            }
        }
        return ScreenPlan.annexB(raw, parameterSets: sets).map { Out(bytes: $0, time: time, key: key, turn: turn) }
    }

    private func remake(_ w: Int, _ h: Int) {
        drop()
        (width, height) = (w, h)
        let buffers: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferWidthKey: w,
                                     kCVPixelBufferHeightKey: h, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferPoolCreate(nil, nil, buffers as CFDictionary, &pool)
        VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                   imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &encoder)
        guard let encoder else { return }
        // Baseline, as film.js: it cannot reorder, so no decoder waits. Apple's own low-latency mode presses High only.
        let want: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Baseline_AutoLevel, kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
            kVTCompressionPropertyKey_ExpectedFrameRate: 30, kVTCompressionPropertyKey_MaxKeyFrameInterval: 100_000,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true]
        for (k, v) in want { VTSessionSetProperty(encoder, key: k, value: v as AnyObject) }   // one an older phone lacks is passed over
        rate()
        VTCompressionSessionPrepareToEncodeFrames(encoder)
    }

    private func rate() {
        guard let encoder else { return }
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: kbps * 1000))
        VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_DataRateLimits, value: [kbps * 1000 / 8 / 4, 0.25] as CFArray)   // bytes, in a quarter second: one large picture may not hold up the road for longer
    }

    func drop() {
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil; pool = nil; last = nil; width = 0; height = 0
        inside = 0; run += 1   // it may never call back for what was inside
    }

    deinit { drop() }
}
