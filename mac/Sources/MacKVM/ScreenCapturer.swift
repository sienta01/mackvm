import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Something that produces frames to encode: the real screen or the test pattern.
protocol FrameSource: AnyObject {
    /// Called on the video queue given at creation.
    var onFrame: ((CVPixelBuffer) -> Void)? { get set }
    /// Interleaved little-endian Int16 PCM, with sample rate and channel count.
    var onAudio: ((Data, Int, Int) -> Void)? { get set }
    /// The source stopped on its own (display removed, permission revoked, ...).
    var onStop: ((Error?) -> Void)? { get set }
    func start() async throws
    func stop()
}

/// Captures one display (and optionally system audio) with ScreenCaptureKit.
final class ScreenCapturer: NSObject, FrameSource, SCStreamOutput, SCStreamDelegate {
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onAudio: ((Data, Int, Int) -> Void)?
    var onStop: ((Error?) -> Void)?

    let displayID: CGDirectDisplayID
    let width: Int
    let height: Int
    let fps: Int
    let captureAudio: Bool

    private let videoQueue: DispatchQueue
    private let audioQueue = DispatchQueue(label: "mackvm.audio", qos: .userInteractive)
    private var stream: SCStream?

    init(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, captureAudio: Bool, videoQueue: DispatchQueue) {
        self.displayID = displayID
        self.width = width
        self.height = height
        self.fps = fps
        self.captureAudio = captureAudio
        self.videoQueue = videoQueue
    }

    func start() async throws {
        let display = try await ScreenCapturer.findDisplay(displayID)

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        // 90 % of the frame interval: with exactly 1/fps, frames the compositor delivers a hair
        // early are dropped and a 60 Hz display can end up captured at 30 fps.
        if let ms = Settings.shared.captureIntervalOverride {
            config.minimumFrameInterval = ms == 0 ? .zero : CMTime(seconds: ms / 1000, preferredTimescale: 1_000_000)
        } else {
            config.minimumFrameInterval = CMTime(value: 9, timescale: CMTimeScale(fps * 10))
        }
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange  // NV12, what the encoder wants
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = true
        config.queueDepth = 6
        if captureAudio {
            config.capturesAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if captureAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }
        try await stream.startCapture()
        self.stream = stream
        Log.info("Capturing display \(displayID) at \(width)x\(height) @\(fps) fps\(captureAudio ? " with audio" : "")")
    }

    func stop() {
        guard let stream else { return }
        self.stream = nil
        onFrame = nil
        onAudio = nil
        onStop = nil
        stream.stopCapture { error in
            if let error { Log.debug("stopCapture: \(error)") }
        }
    }

    /// A freshly created virtual display takes a moment to show up in ScreenCaptureKit.
    static func findDisplay(_ id: CGDirectDisplayID) async throws -> SCDisplay {
        var lastError: Error?
        for _ in 0..<30 {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                if let display = content.displays.first(where: { $0.displayID == id }) {
                    return display
                }
            } catch {
                lastError = error
                if ScreenCapturer.isPermissionError(error) { throw ScreenCapturer.permissionError }
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        throw lastError ?? KVMError.message("Display \(id) is not available for capture")
    }

    static let permissionError = KVMError.message(
        "Screen Recording permission is missing on the Mac. Open System Settings → Privacy & Security → Screen & System Audio Recording, enable MacKVM, then reconnect.")

    static func isPermissionError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.userDeclined.rawValue
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen: handleVideo(sampleBuffer)
        case .audio: handleAudio(sampleBuffer)
        default: break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.warn("Screen capture stopped: \(error.localizedDescription)")
        onStop?(error)
    }

    private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        guard sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame?(pixelBuffer)
    }

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        guard let onAudio, let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 else { return }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let channels = Int(asbd.mChannelsPerFrame)
        guard frames > 0, channels > 0 else { return }

        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard listSize > 0 else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: listSize,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block) == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let outChannels = 2
        var out = Data(count: frames * outChannels * 2)
        out.withUnsafeMutableBytes { dst in
            let samples = dst.bindMemory(to: Int16.self)
            for c in 0..<outChannels {
                let src = min(c, channels - 1)
                let pointer: UnsafePointer<Float>?
                let stride: Int
                if nonInterleaved {
                    guard src < buffers.count else { continue }
                    pointer = buffers[src].mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)) }
                    stride = 1
                } else {
                    pointer = buffers[0].mData.map { UnsafePointer($0.assumingMemoryBound(to: Float.self)).advanced(by: src) }
                    stride = channels
                }
                guard let pointer else { continue }
                for f in 0..<frames {
                    let v = max(-1, min(1, pointer[f * stride]))
                    samples[f * outChannels + c] = Int16(v * 32767).littleEndian
                }
            }
        }
        onAudio(out, Int(asbd.mSampleRate), outChannels)
    }
}
