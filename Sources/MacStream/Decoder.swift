import AVFoundation
import CoreMedia
import VideoToolbox

/// Annex-B H.264 in, display-ready sample buffers out. Same pipeline as the Mac viewer.
public final class H264Decoder {
    public init() {}
    public var onFrame: ((CMSampleBuffer) -> Void)?
    public var onNeedKeyframe: (() -> Void)?

    private let queue = DispatchQueue(label: "tandem.decode")
    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var ptsBase: Int64?
    private var inFlight = 0 // guarded by lock

    public func reset() {
        queue.async { self.invalidate() }
    }

    public func submit(_ annexB: Data, isKey: Bool, ptsUs: Int64) {
        queue.async { self.decode(annexB, isKey: isKey, ptsUs: ptsUs) }
    }

    private func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        sps = nil
        pps = nil
        ptsBase = nil
    }

    private func decode(_ annexB: Data, isKey: Bool, ptsUs: Int64) {
        if ptsBase == nil { ptsBase = ptsUs }
        let pts = CMTime(value: ptsUs &- (ptsBase ?? ptsUs), timescale: 1_000_000)
        let (avcc, newSPS, newPPS) = Self.toAVCC(annexB, isKey: isKey)
        if isKey, let newSPS, let newPPS, (newSPS != sps || newPPS != pps) {
            sps = newSPS
            pps = newPPS
            makeSession(sps: newSPS, pps: newPPS)
        }
        guard let session, let format, !avcc.isEmpty else {
            onNeedKeyframe?()
            return
        }
        lock.lock()
        // Behind on decoding: drop deltas (the next keyframe repairs the picture), never keyframes.
        if !isKey && inFlight > 2 { lock.unlock(); return }
        inFlight += 1
        lock.unlock()

        let count = avcc.count
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                 blockLength: count, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: count,
                                                 flags: CMBlockBufferFlags(kCMBlockBufferAssureMemoryNowFlag),
                                                 blockBufferOut: &block) == noErr,
              let block,
              avcc.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                   offsetIntoDestination: 0, dataLength: count) }) == noErr
        else { finishOne(); return }

        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: [timing],
                                        sampleSizeEntryCount: 1, sampleSizeArray: [count],
                                        sampleBufferOut: &sample) == noErr, let sample
        else { finishOne(); return }

        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
                                                       flags: VTDecodeFrameFlags._EnableAsynchronousDecompression,
                                                       frameOptions: nil, infoFlagsOut: nil) { [weak self] st, _, image, _, _ in
            guard let self else { return }
            self.finishOne()
            guard st == noErr, let image else { return }
            self.show(image)
        }
        if status != noErr {
            finishOne()
            onNeedKeyframe?()
        }
    }

    private func finishOne() {
        lock.lock()
        inFlight -= 1
        lock.unlock()
    }

    private func show(_ image: CVPixelBuffer) {
        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
                                                           formatDescriptionOut: &fmt) == noErr, let fmt else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, dataReady: true,
                                                 makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt,
                                                 sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample
        else { return }
        // Show on arrival, not at a timestamp: a queued frame is only added latency.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        onFrame?(sample)
    }

    private func makeSession(sps: Data, pps: Data) {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        var fmt: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsPtr in
            pps.withUnsafeBytes { ppsPtr in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: [spsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                           ppsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self)],
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4,
                    formatDescriptionOut: &fmt)
            }
        }
        guard status == noErr, let fmt else { return }
        format = fmt
        var created: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt,
                                           decoderSpecification: nil, imageBufferAttributes: nil,
                                           outputCallback: nil, decompressionSessionOut: &created) == noErr,
              let created else { return }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
    }

    /// One pass over Annex-B data: returns the AVCC payload plus SPS/PPS (keyframes only).
    static func toAVCC(_ data: Data, isKey: Bool) -> (avcc: Data, sps: Data?, pps: Data?) {
        var avcc = Data()
        avcc.reserveCapacity(data.count + 16)
        var sps: Data?
        var pps: Data?
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var starts: [(index: Int, codeLen: Int)] = []
            var i = 0
            while i + 3 <= count {
                if base[i] == 0 && base[i + 1] == 0 && base[i + 2] == 1 {
                    starts.append((i, 3)); i += 3
                } else if i + 4 <= count && base[i] == 0 && base[i + 1] == 0 && base[i + 2] == 0 && base[i + 3] == 1 {
                    starts.append((i, 4)); i += 4
                } else {
                    i += 1
                }
            }
            for (idx, (start, codeLen)) in starts.enumerated() {
                let nalStart = start + codeLen
                let nalEnd = idx + 1 < starts.count ? starts[idx + 1].index : count
                guard nalStart < nalEnd, nalStart < count else { continue }
                let nalType = Int(base[nalStart] & 0x1F)
                if isKey && nalType == 7 && sps == nil {
                    sps = Data(bytes: base + nalStart, count: nalEnd - nalStart)
                } else if isKey && nalType == 8 && pps == nil {
                    pps = Data(bytes: base + nalStart, count: nalEnd - nalStart)
                }
                if nalType != 7 && nalType != 8 {
                    var len = UInt32(nalEnd - nalStart).bigEndian
                    avcc.append(Data(bytes: &len, count: 4))
                    avcc.append(base + nalStart, count: nalEnd - nalStart)
                }
            }
        }
        return (avcc, sps, pps)
    }
}

func unpackAnnexB(_ bytes: Data) -> (avcc: Data, sps: Data?, pps: Data?) { H264Decoder.toAVCC(bytes, isKey: true) }
