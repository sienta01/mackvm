import CoreMedia
import Foundation
import VideoToolbox

/// Hardware H.264 encoder tuned for interactive use: low-latency rate control,
/// no B-frames (one frame in, one frame out), keyframes on demand.
final class VideoEncoder {
    struct Frame {
        let data: Data              // AVCC: 4-byte big-endian length-prefixed NAL units
        let isKeyframe: Bool
        let timestampMicros: Double
        /// avcC record when the parameter sets changed (always on the first keyframe).
        let avcC: Data?
    }

    let width: Int
    let height: Int
    let fps: Int
    let bitrate: Int

    /// Called on a VideoToolbox thread.
    var onFrame: ((Frame) -> Void)?
    /// Called when a submitted frame produced no output.
    var onDrop: (() -> Void)?

    private var session: VTCompressionSession?
    private var lastAvcC: Data?
    private let lock = NSLock()

    init(width: Int, height: Int, fps: Int, bitrate: Int) throws {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate

        var created: VTCompressionSession?
        let lowLatency: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: lowLatency as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        if status != noErr || created == nil {
            Log.warn("Low-latency H.264 encoder unavailable (\(status)); using the default rate control")
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        }
        guard status == noErr, let session = created else {
            throw KVMError.message("Could not create the H.264 encoder (error \(status))")
        }
        self.session = session

        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        if set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel) != noErr {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        }
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (fps * 30) as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 30 as CFNumber)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(session)
        Log.info("Encoder ready: H.264 \(width)x\(height) @\(fps) fps, \(bitrate / 1_000_000) Mb/s")
    }

    deinit {
        invalidate()
    }

    @discardableResult
    private func set(_ key: CFString, _ value: CFTypeRef?) -> OSStatus {
        guard let session else { return -1 }
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr { Log.debug("VTSessionSetProperty \(key) failed: \(status)") }
        return status
    }

    /// Returns false if the frame was not submitted (no output callback will follow).
    @discardableResult
    func encode(_ pixelBuffer: CVPixelBuffer, forceKeyframe: Bool) -> Bool {
        lock.lock()
        let session = self.session
        lock.unlock()
        guard let session else { return false }

        // Host time keeps timestamps strictly increasing even when a frame is re-encoded.
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        let props: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            self?.handleOutput(status: status, sample: sample, pts: pts)
        }
        if status != noErr {
            Log.warn("Encode failed: \(status)")
            return false
        }
        return true
    }

    func invalidate() {
        lock.lock()
        let session = self.session
        self.session = nil
        lock.unlock()
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
    }

    private func handleOutput(status: OSStatus, sample: CMSampleBuffer?, pts: CMTime) {
        guard status == noErr, let sample, CMSampleBufferDataIsReady(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else {
            onDrop?()
            return
        }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool, notSync {
            isKeyframe = false
        }

        var avcC: Data?
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sample),
           let record = VideoEncoder.avcC(from: format) {
            lock.lock()
            if record != lastAvcC {
                lastAvcC = record
                avcC = record
            }
            lock.unlock()
        }

        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let copyStatus = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == noErr else {
            onDrop?()
            return
        }
        let micros = pts.isValid ? Double(pts.value) * 1_000_000 / Double(pts.timescale) : 0
        onFrame?(Frame(data: data, isKeyframe: isKeyframe, timestampMicros: micros, avcC: avcC))
    }

    /// The AVCDecoderConfigurationRecord WebCodecs needs as `description`.
    static func avcC(from format: CMFormatDescription) -> Data? {
        if let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
           let avcC = atoms["avcC"] as? Data, avcC.count > 6 {
            return avcC
        }
        // Build it from the parameter sets.
        var sets: [Data] = []
        var count = 0
        var nalLength: Int32 = 4
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                                 parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                                 nalUnitHeaderLengthOut: &nalLength) == noErr, count >= 2 else { return nil }
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                     parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                     nalUnitHeaderLengthOut: nil) == noErr, let ptr else { return nil }
            sets.append(Data(bytes: ptr, count: size))
        }
        let sps = sets.filter { ($0.first ?? 0) & 0x1F == 7 }
        let pps = sets.filter { ($0.first ?? 0) & 0x1F == 8 }
        guard let firstSPS = sps.first, firstSPS.count >= 4 else { return nil }
        var record = Data([1, firstSPS[1], firstSPS[2], firstSPS[3], 0xFC | UInt8(nalLength - 1), 0xE0 | UInt8(sps.count)])
        for s in sps { record.append(UInt8(s.count >> 8)); record.append(UInt8(s.count & 0xFF)); record.append(s) }
        record.append(UInt8(pps.count))
        for p in pps { record.append(UInt8(p.count >> 8)); record.append(UInt8(p.count & 0xFF)); record.append(p) }
        return record
    }

    /// RFC 6381 codec string, e.g. "avc1.640033", read from the avcC record.
    static func codecString(avcC: Data) -> String {
        let bytes = [UInt8](avcC)
        guard bytes.count >= 4 else { return "avc1.640033" }
        return String(format: "avc1.%02x%02x%02x", bytes[1], bytes[2], bytes[3])
    }

    static func bitrate(width: Int, height: Int, fps: Int, quality: Quality) -> Int {
        let raw = Double(width * height * fps) * quality.bitsPerPixel
        return Int(min(max(raw, 2_000_000), 150_000_000))
    }
}

/// End-to-end flow control: the client acknowledges every video frame it receives.
/// When too many frames are unacknowledged we stop encoding (keeping only the newest
/// captured frame) instead of letting latency pile up in socket buffers.
final class FlowControl {
    private let lock = NSLock()
    private var lastSent: UInt32 = 0
    private var lastAcked: UInt32 = 0
    private var encoding = 0
    private var lastProgress = CFAbsoluteTimeGetCurrent()
    let maxInFlight: Int

    init(maxInFlight: Int = 3) {
        self.maxInFlight = maxInFlight
    }

    func reset() {
        lock.lock()
        lastSent = 0
        lastAcked = 0
        encoding = 0
        lastProgress = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    var inFlight: Int {
        lock.lock(); defer { lock.unlock() }
        return Int(lastSent &- lastAcked) + encoding
    }

    /// Reserves a slot for one encode if the pipe is not congested.
    func tryBeginEncode() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let inFlight = Int(lastSent &- lastAcked) + encoding
        if inFlight < maxInFlight {
            encoding += 1
            return true
        }
        // Never stall forever if acknowledgements stop arriving.
        if CFAbsoluteTimeGetCurrent() - lastProgress > 1.0 {
            Log.warn("No acknowledgements for 1 s (\(inFlight) frames in flight); resetting flow control")
            lastAcked = lastSent
            encoding = 1
            lastProgress = CFAbsoluteTimeGetCurrent()
            return true
        }
        return false
    }

    /// The encoder produced the frame: returns its sequence number.
    func didEncode() -> UInt32 {
        lock.lock(); defer { lock.unlock() }
        encoding = max(0, encoding - 1)
        lastSent &+= 1
        return lastSent
    }

    func didDrop() {
        lock.lock(); defer { lock.unlock() }
        encoding = max(0, encoding - 1)
    }

    func ack(_ seq: UInt32) {
        lock.lock(); defer { lock.unlock() }
        // Accept only acknowledgements that move forward (wrapping comparison).
        let delta = seq &- lastAcked
        if delta > 0 && delta < 0x8000_0000 && Int32(bitPattern: lastSent &- seq) >= 0 {
            lastAcked = seq
            lastProgress = CFAbsoluteTimeGetCurrent()
        }
    }
}
