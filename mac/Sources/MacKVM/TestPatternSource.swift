import CoreGraphics
import CoreText
import CoreVideo
import Foundation

/// A generated, animated picture used to check the video and input path without
/// Screen Recording permission. It draws the remote mouse position and last key, so a
/// round trip (laptop input -> Mac -> picture -> laptop) is visible.
final class TestPatternSource: FrameSource {
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onAudio: ((Data, Int, Int) -> Void)?
    var onStop: ((Error?) -> Void)?

    let width: Int
    let height: Int
    let fps: Int

    private let queue: DispatchQueue
    private let injector: InputInjector
    private var timer: DispatchSourceTimer?
    private var pool: CVPixelBufferPool?
    private var frameNumber = 0
    private let started = CFAbsoluteTimeGetCurrent()
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init(width: Int, height: Int, fps: Int, queue: DispatchQueue, injector: InputInjector) {
        self.width = width
        self.height = height
        self.fps = fps
        self.queue = queue
        self.injector = injector
    }

    func start() async throws {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess, let pool else {
            throw KVMError.message("Could not allocate test pattern buffers")
        }
        self.pool = pool
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / fps), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.render() }
        timer.resume()
        self.timer = timer
        Log.info("Test pattern \(width)x\(height) @\(fps) fps")
    }

    func stop() {
        timer?.cancel()
        timer = nil
        onFrame = nil
    }

    private func render() {
        guard let pool else { return }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }

        frameNumber += 1
        let w = CGFloat(width), h = CGFloat(height)
        let t = CFAbsoluteTimeGetCurrent() - started
        // CoreGraphics' origin is bottom-left; convert top-left y with (h - y).

        ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // 100 px grid to check scaling and sharpness.
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08))
        ctx.setLineWidth(1)
        for x in stride(from: 0, to: w, by: 100) { ctx.stroke(CGRect(x: x + 0.5, y: 0, width: 0, height: h)) }
        for y in stride(from: 0, to: h, by: 100) { ctx.stroke(CGRect(x: 0, y: h - y - 0.5, width: w, height: 0)) }

        // Edge markers: one pixel on every border must be visible on the laptop.
        ctx.setStrokeColor(CGColor(srgbRed: 0.95, green: 0.35, blue: 0.3, alpha: 1))
        ctx.stroke(CGRect(x: 0.5, y: 0.5, width: w - 1, height: h - 1))

        // Moving bar shows motion smoothness and latency.
        let barX = (sin(t * 1.6) * 0.5 + 0.5) * (w - 60)
        ctx.setFillColor(CGColor(srgbRed: 0.25, green: 0.6, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: barX, y: 0, width: 60, height: h * 0.12))

        let state = injector.debugState()
        let scale = max(1, h / 1080)
        drawText("MacKVM test pattern", x: 60 * scale, y: 140 * scale, size: 56 * scale, in: ctx, height: h)
        let clock = String(format: "frame %d   t = %.3f s   %dx%d @ %d fps", frameNumber, t, width, height, fps)
        drawText(clock, x: 60 * scale, y: 210 * scale, size: 28 * scale, in: ctx, height: h, alpha: 0.85)
        let mouse = String(format: "mouse %.3f, %.3f   buttons %@", state.x, state.y, state.buttons.isEmpty ? "none" : state.buttons)
        drawText(mouse, x: 60 * scale, y: 270 * scale, size: 28 * scale, in: ctx, height: h, alpha: 0.85)
        drawText("last input: \(state.lastEvent)", x: 60 * scale, y: 320 * scale, size: 28 * scale, in: ctx, height: h, alpha: 0.85)
        drawText("events: \(state.eventCount)   injecting: \(state.injecting ? "yes" : "no (dry run)")",
                 x: 60 * scale, y: 370 * scale, size: 28 * scale, in: ctx, height: h, alpha: 0.6)

        // Crosshair where the laptop's pointer is.
        let px = CGFloat(state.x) * w, py = h - CGFloat(state.y) * h
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 0.85, blue: 0.2, alpha: 1))
        ctx.setLineWidth(2 * scale)
        ctx.strokeEllipse(in: CGRect(x: px - 14 * scale, y: py - 14 * scale, width: 28 * scale, height: 28 * scale))
        ctx.stroke(CGRect(x: px - 30 * scale, y: py, width: 60 * scale, height: 0))
        ctx.stroke(CGRect(x: px, y: py - 30 * scale, width: 0, height: 60 * scale))

        onFrame?(buffer)
    }

    private func drawText(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat, in ctx: CGContext, height: CGFloat, alpha: CGFloat = 1) {
        let font = CTFontCreateWithName("Menlo" as CFString, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(srgbRed: 1, green: 1, blue: 1, alpha: alpha),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        ctx.textPosition = CGPoint(x: x, y: height - y)
        CTLineDraw(line, ctx)
    }
}
