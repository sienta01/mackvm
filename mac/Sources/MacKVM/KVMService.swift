import Foundation

/// The part of MacKVM the laptop talks to: web server, discovery and streaming. It runs only
/// while this session is on the Mac's screen, so that of all the logged-in accounts and the
/// login window, the laptop always reaches the one a monitor would show.
///
/// There is no handshake between the copies: the one leaving the screen lets go of the port
/// and drops the laptop, the one arriving keeps asking for the port, and the laptop reconnects.
final class KVMService {
    let settings: Settings
    let controller: StreamController
    private let server: HTTPServer
    private let discovery: DiscoveryResponder
    private let monitor = ConsoleMonitor()

    /// Main thread.
    private(set) var isServing = false
    private(set) var isListening = false

    init(settings: Settings) {
        self.settings = settings
        controller = StreamController(settings: settings)
        server = HTTPServer(port: settings.port, settings: settings)
        discovery = DiscoveryResponder(port: settings.port, settings: settings)
        server.onWebSocket = { [weak self] ws, peer, directLink in
            self?.controller.adopt(ws, peer: peer, directLink: directLink)
        }
        server.onListening = { [weak self] listening in self?.listeningChanged(listening) }
    }

    func start() {
        // The test pattern needs no screen, so it also runs in a background session or over SSH.
        guard !settings.testPattern else { resume(); return }
        monitor.onChange = { [weak self] state in self?.sessionChanged(state) }
        monitor.start()
        if !shouldServe(monitor.state) {
            Log.info("This session is not on the screen; waiting until it is (\(monitor.state.summary))")
        }
        sessionChanged(monitor.state)
    }

    func stop() {
        monitor.stop()
        suspend()
    }

    private func shouldServe(_ state: ConsoleState) -> Bool {
        state.shouldServe(loginWindow: settings.loginWindowMode, uid: getuid())
    }

    private func sessionChanged(_ state: ConsoleState) {
        let serve = shouldServe(state)
        if serve != isServing {
            Log.info("This session is \(serve ? "now" : "no longer") on the screen (\(state.summary))")
            if serve { resume() } else { suspend() }
        }
        if serve && state.locked { controller.screenLocked() }
    }

    private func resume() {
        guard !isServing else { return }
        isServing = true
        controller.resume()
        server.start()
    }

    private func suspend() {
        guard isServing else { return }
        isServing = false
        isListening = false
        discovery.stop()
        controller.suspend()
        server.stop()
    }

    /// Answer "is MacKVM here?" only once a laptop can really connect to this copy.
    private func listeningChanged(_ listening: Bool) {
        guard isServing else { return }
        isListening = listening
        discovery.stop()
        if listening { startDiscovery() }
        controller.onChange?()
    }

    private func startDiscovery(attempt: Int = 1) {
        guard isListening else { return }
        do {
            try discovery.start()
        } catch {
            if attempt == 1 { Log.error("Could not start discovery: \(error.localizedDescription); trying again") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.startDiscovery(attempt: attempt + 1) }
        }
    }
}

extension ConsoleState {
    /// For the log, where a wrong guess about a session has to be diagnosed afterwards.
    var summary: String {
        func text<T>(_ value: T?) -> String { value.map { "\($0)" } ?? "unknown" }
        return "on console: \(text(onConsole)), logged in: \(text(loginDone)), locked: \(locked), console user: \(text(consoleUID))"
    }
}
