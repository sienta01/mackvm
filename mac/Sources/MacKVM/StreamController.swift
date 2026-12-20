import AppKit
import CoreGraphics
import CoreVideo
import Foundation

/// Owns the active client and the capture -> encode -> send pipeline.
/// Only one laptop controls the Mac at a time; a new connection replaces the old one.
final class StreamController: ClientSessionDelegate {
    struct StreamInfo {
        var peer: String
        var client: String
        var width: Int
        var height: Int
        var fps: Int
        var source: String
        var measuredFPS: Double = 0
        var megabitsPerSecond: Double = 0
    }

    enum Status {
        case idle
        case starting(peer: String)
        case streaming(StreamInfo)
        case failed(peer: String, message: String)
    }

    let settings: Settings
    let injector: InputInjector
    let displays = VirtualDisplayManager()

    /// Main thread.
    private(set) var status: Status = .idle
    var onChange: (() -> Void)?

    private let clipboard = ClipboardSync()
    private let power = PowerAssertion()

    // Main-thread state
    private var sessions: [ObjectIdentifier: ClientSession] = [:]
    private var active: ClientSession?
    private var activeScreen: ClientScreen?
    private var source: FrameSource?
    private var generation = 0
    private var statsTimer: Timer?
    private var recentRestarts: [Date] = []
    private var pendingDisplayRemoval: DispatchWorkItem?
    private var suspended = true
    private var startFailures = 0
    private var leavingLockScreen = false

    /// With a monitor attached, how long the virtual display outlives the laptop's connection
    /// (long enough for a reconnect to find the windows where they were).
    static let displayRemovalDelay: TimeInterval = 20

    // Encode-queue state
    private let encodeQueue = DispatchQueue(label: "mackvm.encode", qos: .userInteractive)
    private var encoder: VideoEncoder?
    private var latestFrame: CVPixelBuffer?
    private var latestFrameEncoded = true
    private var keyframeRequested = true
    private let flow = FlowControl(maxInFlight: 3)

    // Statistics
    private let statsLock = NSLock()
    private var statFrames = 0
    private var statCaptured = 0
    private var statFlowBlocked = 0
    private var statBytes = 0

    init(settings: Settings) {
        self.settings = settings
        injector = InputInjector(atLoginWindow: settings.loginWindowMode)
        injector.dryRun = !settings.injectInput
        clipboard.onLocalChange = { [weak self] text in
            guard let self, self.settings.clipboardEnabled else { return }
            self.active?.send(["t": "clipboard", "text": text])
        }
    }

    var hasActiveClient: Bool { active != nil }

    /// This session came on the screen: laptops may connect.
    func resume() {
        suspended = false
        leavingLockScreen = false
        Task { @MainActor in await prepareDisplay() }
    }

    /// Another account or the login window is on the screen now. Nothing can be captured here,
    /// and the virtual display has to make room for the one the other copy creates.
    func suspend() {
        suspended = true
        generation += 1
        pendingDisplayRemoval?.cancel()
        pendingDisplayRemoval = nil
        active?.isActive = false
        active = nil
        activeScreen = nil
        teardownPipeline()
        displays.destroy()
        status = .idle
        notify()
    }

    /// macOS streams only black for a locked screen and ignores input there. The login window
    /// can be controlled, so take a connected laptop there; logging in unlocks the account.
    func screenLocked() {
        guard !suspended, !leavingLockScreen, let session = active, AccountSwitching.isInstalled,
              !settings.loginWindowMode, !settings.testPattern else { return }
        leavingLockScreen = true
        // An account that was just logged in to can still count as locked for a moment.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            guard !self.suspended, self.active === session, ConsoleState.current().locked else {
                self.leavingLockScreen = false
                return
            }
            self.openLoginWindow(for: session)
        }
    }

    private func openLoginWindow(for session: ClientSession) {
        Log.info("The screen is locked; taking the laptop to the login window")
        session.send(["t": "status", "level": "info", "message": "The Mac is locked. Opening its login window…"])
        let switching = AccountSwitching.showLoginWindow()
        DispatchQueue.main.asyncAfter(deadline: .now() + (switching ? 5 : 0)) { [weak self, weak session] in
            guard let self else { return }
            self.leavingLockScreen = false
            guard !self.suspended, ConsoleState.current().locked else { return }
            Log.warn("The login window did not appear; the Mac stays locked")
            session?.send(["t": "status", "level": "error",
                           "message": "The Mac is locked and its login window did not open. Unlock it on the Mac or with Screen Sharing."])
        }
    }

    /// Recreate the last laptop's display at launch so a headless Mac has a proper screen.
    /// Beside a monitor it would only be an empty screen until the laptop connects.
    @MainActor
    private func prepareDisplay() async {
        guard !settings.testPattern, !settings.loginWindowMode, settings.displaySource == .virtual,
              let last = settings.lastClient else { return }
        guard VirtualDisplayManager.otherDisplays().isEmpty else {
            Log.info("The Mac has a display of its own; the virtual display will appear when the laptop connects")
            return
        }
        do {
            _ = try await displays.ensure(DisplayPlan.make(for: last, scaling: settings.scaling))
            if suspended { displays.destroy() }
        } catch {
            Log.warn("Could not create the virtual display at launch: \(error.localizedDescription)")
        }
    }

    /// Called on the network queue for every new WebSocket.
    func adopt(_ ws: WebSocket, peer: String, directLink: Bool) {
        let session = ClientSession(ws: ws, peer: peer, directLink: directLink, settings: settings)
        session.delegate = self
        DispatchQueue.main.async { self.sessions[ObjectIdentifier(session)] = session }
        Log.info("Client \(peer) connected\(directLink ? " over a direct cable" : "")")
        session.start()
    }

    /// Apply changed settings (quality, display source, scaling, ...) to the running stream.
    func restart() {
        DispatchQueue.main.async {
            guard let session = self.active, let screen = self.activeScreen else { return }
            Task { @MainActor in await self.startPipeline(for: session, screen: screen) }
        }
    }

    func removeVirtualDisplay() {
        DispatchQueue.main.async {
            guard self.active == nil else { return }
            self.displays.destroy()
            self.notify()
        }
    }

    func disconnectClient() {
        DispatchQueue.main.async {
            self.active?.close(reason: "Disconnected from the Mac.")
        }
    }

    // MARK: - ClientSessionDelegate (network queue)

    func sessionDidAuthenticate(_ session: ClientSession, screen: ClientScreen) {
        DispatchQueue.main.async {
            guard !self.suspended else { session.close(); return }
            if let old = self.active, old !== session {
                old.isActive = false
                old.close(reason: "Another computer connected to this Mac.")
            }
            self.active = session
            self.activeScreen = screen
            session.isActive = true
            self.pendingDisplayRemoval?.cancel()
            self.pendingDisplayRemoval = nil
            self.recentRestarts.removeAll()
            self.startFailures = 0
            if !self.settings.testPattern && !self.settings.loginWindowMode { self.settings.lastClient = screen }
            if ConsoleState.current().locked { self.screenLocked() }
            Task { @MainActor in await self.startPipeline(for: session, screen: screen) }
        }
    }

    func sessionDidClose(_ session: ClientSession) {
        DispatchQueue.main.async {
            self.sessions.removeValue(forKey: ObjectIdentifier(session))
            guard self.active === session else { return }
            self.active = nil
            self.activeScreen = nil
            self.generation += 1
            self.teardownPipeline()
            self.status = .idle
            self.notify()
            self.scheduleDisplayRemoval()
        }
    }

    /// A headless Mac keeps the virtual display between connections, so windows stay where they
    /// are. Next to a monitor it is an extra screen nobody looks at while the laptop is away,
    /// where the pointer and new windows get lost, so it goes soon after the laptop does.
    private func scheduleDisplayRemoval() {
        pendingDisplayRemoval?.cancel()
        pendingDisplayRemoval = nil
        guard displays.isActive, !VirtualDisplayManager.otherDisplays().isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active == nil, self.displays.isActive,
                  !VirtualDisplayManager.otherDisplays().isEmpty else { return }
            Log.info("The laptop is gone and the Mac has a display of its own")
            self.displays.destroy()
            self.notify()
        }
        pendingDisplayRemoval = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.displayRemovalDelay, execute: work)
    }

    func session(_ session: ClientSession, didReceiveControl message: [String: Any]) {
        guard session.isActive, let type = message["t"] as? String else { return }
        switch type {
        case "keyframe":
            encodeQueue.async {
                self.keyframeRequested = true
                self.latestFrameEncoded = false
                self.encodeLatestIfPossible()
            }
        case "ping":
            session.send(["t": "pong", "ts": message["ts"] ?? 0])
        case "clipboard":
            if settings.clipboardEnabled, let text = message["text"] as? String, text.utf8.count <= 1_000_000 {
                clipboard.setRemoteText(text)
            }
        case "release-all":
            injector.releaseAll()
        default:
            Log.debug("Unknown control message \(type)")
        }
    }

    func session(_ session: ClientSession, didReceiveInput data: Data) {
        injector.handle(data)
    }

    func session(_ session: ClientSession, didAcknowledge sequence: UInt32) {
        flow.ack(sequence)
        encodeQueue.async { self.encodeLatestIfPossible() }
    }

    // MARK: - Pipeline (main thread)

    @MainActor
    private func startPipeline(for session: ClientSession, screen: ClientScreen) async {
        teardownPipeline()
        generation += 1
        let gen = generation
        status = .starting(peer: session.peer)
        notify()
        power.begin()

        do {
            let fps = settings.fpsOverride ?? (settings.testPattern ? 30 : settings.fps)
            var displayID: CGDirectDisplayID?
            var width: Int
            var height: Int
            let title: String

            if settings.testPattern {
                let plan = DisplayPlan.make(for: screen, scaling: .native)
                (width, height) = (plan.pixelWidth, plan.pixelHeight)
                title = "Test pattern"
            } else if usesVirtualDisplay {
                let plan = DisplayPlan.make(for: screen, scaling: settings.scaling)
                let id = try await displays.ensure(plan)
                guard gen == generation else { return }
                displayID = id
                (width, height) = VirtualDisplayManager.pixelSize(of: id)
                title = "Virtual display, \(plan)"
            } else {
                displays.destroy()
                let id = CGMainDisplayID()
                displayID = id
                let (pw, ph) = VirtualDisplayManager.pixelSize(of: id)
                // Downscale to the laptop panel; never upscale.
                let f = min(1, Double(screen.pixelWidth) / Double(pw), Double(screen.pixelHeight) / Double(ph))
                (width, height) = (Int(Double(pw) * f), Int(Double(ph) * f))
                title = "Main display"
            }
            // Fit H.264 limits and keep even dimensions for 4:2:0.
            let pixels = width * height
            if pixels > DisplayPlan.maxPixels {
                let f = (Double(DisplayPlan.maxPixels) / Double(pixels)).squareRoot()
                width = Int(Double(width) * f)
                height = Int(Double(height) * f)
            }
            width = max(320, width / 2 * 2)
            height = max(200, height / 2 * 2)

            let bitrate = VideoEncoder.bitrate(width: width, height: height, fps: fps, quality: settings.quality)
            let encoder = try VideoEncoder(width: width, height: height, fps: fps, bitrate: bitrate)
            wire(encoder, to: session)

            let newSource: FrameSource
            if settings.testPattern {
                newSource = TestPatternSource(width: width, height: height, fps: fps, queue: encodeQueue, injector: injector)
            } else {
                newSource = ScreenCapturer(displayID: displayID ?? CGMainDisplayID(), width: width, height: height,
                                           fps: fps, captureAudio: streamsAudio, videoQueue: encodeQueue)
            }
            newSource.onFrame = { [weak self] buffer in self?.frameCaptured(buffer) }
            newSource.onAudio = { [weak session] pcm, rate, channels in
                session?.sendAudio(pcm, sampleRate: rate, channels: channels)
            }
            newSource.onStop = { [weak self] error in
                DispatchQueue.main.async { self?.captureStopped(error, generation: gen) }
            }

            flow.reset()
            encodeQueue.sync {
                self.encoder = encoder
                self.latestFrame = nil
                self.latestFrameEncoded = true
                self.keyframeRequested = true
            }

            try await newSource.start()
            guard gen == generation, active === session else {
                newSource.stop()
                return
            }
            source = newSource
            startFailures = 0
            injector.displayID = displayID ?? CGMainDisplayID()
            if settings.clipboardEnabled && !settings.loginWindowMode { clipboard.start() }

            session.send([
                "t": "streaming", "width": width, "height": height, "fps": fps, "source": title,
                "audio": streamsAudio && !settings.testPattern,
                "injecting": settings.injectInput,
            ])
            status = .streaming(StreamInfo(peer: session.peer, client: session.clientName, width: width,
                                           height: height, fps: fps, source: title))
            startStatsTimer()
            Log.info("Streaming to \(session.peer): \(title), \(width)x\(height) @\(fps) fps")
        } catch {
            guard gen == generation else { return }
            teardownPipeline()
            let message = error.localizedDescription
            Log.error("Could not start streaming: \(message)")
            session.send(["t": "status", "level": "error", "message": message])
            status = .failed(peer: session.peer, message: message)
            retryStart(for: session, screen: screen, generation: gen)
        }
        notify()
    }

    /// Right after an account switch the displays can still be rearranging or waking up.
    private func retryStart(for session: ClientSession, screen: ClientScreen, generation gen: Int) {
        startFailures += 1
        guard startFailures <= 5, Permissions.screenRecording else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard gen == self.generation, self.active === session else { return }
            Task { @MainActor in await self.startPipeline(for: session, screen: screen) }
        }
    }

    /// The login window appears on the Mac's monitor; only a Mac without one needs a virtual display.
    private var usesVirtualDisplay: Bool {
        settings.loginWindowMode ? VirtualDisplayManager.otherDisplays().isEmpty : settings.displaySource == .virtual
    }

    private var streamsAudio: Bool { settings.audioEnabled && !settings.loginWindowMode }

    private func wire(_ encoder: VideoEncoder, to session: ClientSession) {
        let width = encoder.width, height = encoder.height
        encoder.onFrame = { [weak self, weak session] frame in
            guard let self, let session else { return }
            let seq = self.flow.didEncode()
            if let avcC = frame.avcC {
                session.send([
                    "t": "video-config",
                    "codec": VideoEncoder.codecString(avcC: avcC),
                    "width": width, "height": height,
                    "description": avcC.base64EncodedString(),
                ])
            }
            session.sendVideo(sequence: seq, frame: frame)
            self.statsLock.lock()
            self.statFrames += 1
            self.statBytes += frame.data.count
            self.statsLock.unlock()
        }
        encoder.onDrop = { [weak self] in
            guard let self else { return }
            self.flow.didDrop()
            self.encodeQueue.asyncAfter(deadline: .now() + 0.05) {
                self.keyframeRequested = true
                self.latestFrameEncoded = false
                self.encodeLatestIfPossible()
            }
        }
    }

    private func teardownPipeline() {
        source?.stop()
        source = nil
        encodeQueue.sync {
            encoder?.invalidate()
            encoder = nil
            latestFrame = nil
        }
        statsTimer?.invalidate()
        statsTimer = nil
        clipboard.stop()
        injector.releaseAll()
        power.end()
    }

    private func captureStopped(_ error: Error?, generation gen: Int) {
        guard gen == generation, let session = active, let screen = activeScreen else { return }
        let now = Date()
        recentRestarts = recentRestarts.filter { now.timeIntervalSince($0) < 60 } + [now]
        let permissionDenied = error.map(ScreenCapturer.isPermissionError) ?? false
        if permissionDenied || recentRestarts.count > 5 {
            let message = permissionDenied ? ScreenCapturer.permissionError.localizedDescription
                                           : "Screen capture keeps stopping: \(error?.localizedDescription ?? "unknown reason")"
            session.send(["t": "status", "level": "error", "message": message])
            teardownPipeline()
            status = .failed(peer: session.peer, message: message)
            notify()
            return
        }
        Log.info("Restarting capture in 1 s")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard gen == self.generation, self.active === session else { return }
            Task { @MainActor in await self.startPipeline(for: session, screen: screen) }
        }
    }

    // MARK: - Encoding (encode queue)

    private func frameCaptured(_ buffer: CVPixelBuffer) {
        statsLock.lock(); statCaptured += 1; statsLock.unlock()
        latestFrame = buffer
        latestFrameEncoded = false
        encodeLatestIfPossible()
    }

    /// Encodes the newest captured frame unless the client is behind. Frames skipped while
    /// congested are never encoded, so the H.264 reference chain stays intact and the newest
    /// picture is sent as soon as the client catches up.
    private func encodeLatestIfPossible() {
        guard let encoder, let frame = latestFrame, !latestFrameEncoded else { return }
        guard flow.tryBeginEncode() else {
            statsLock.lock(); statFlowBlocked += 1; statsLock.unlock()
            return
        }
        latestFrameEncoded = true
        let key = keyframeRequested
        keyframeRequested = false
        if !encoder.encode(frame, forceKeyframe: key) {
            flow.didDrop()
            keyframeRequested = true
        }
    }

    // MARK: - Status

    private func startStatsTimer() {
        statsTimer?.invalidate()
        statsLock.lock(); statFrames = 0; statBytes = 0; statsLock.unlock()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, case .streaming(var info) = self.status else { return }
            self.statsLock.lock()
            info.measuredFPS = Double(self.statFrames)
            info.megabitsPerSecond = Double(self.statBytes * 8) / 1_000_000
            let captured = self.statCaptured, blocked = self.statFlowBlocked
            self.statFrames = 0
            self.statBytes = 0
            self.statCaptured = 0
            self.statFlowBlocked = 0
            self.statsLock.unlock()
            if captured > 0 {
                Log.debug(String(format: "captured %d, sent %.0f fps, %.1f Mb/s, waited for client %d×, in flight %d",
                                 captured, info.measuredFPS, info.megabitsPerSecond, blocked, self.flow.inFlight))
            }
            self.status = .streaming(info)
            self.notify()
        }
    }

    private func notify() {
        onChange?()
    }
}
