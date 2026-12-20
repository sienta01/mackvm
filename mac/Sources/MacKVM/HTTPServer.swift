import Foundation
import Network

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]  // lowercased names

    static func parse(_ head: Data) -> HTTPRequest? {
        guard let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        var path = String(requestLine[1])
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        return HTTPRequest(method: String(requestLine[0]), path: path, headers: headers)
    }

    var isWebSocketUpgrade: Bool {
        headers["upgrade"]?.lowercased() == "websocket" && headers["sec-websocket-key"] != nil
    }
}

/// One port serves the web client (HTTP) and the stream (WebSocket at /ws).
final class HTTPServer {
    let port: UInt16
    let settings: Settings
    let queue = DispatchQueue(label: "mackvm.net", qos: .userInteractive)

    /// Called on `queue` for every accepted WebSocket: socket, peer address, arrived over a direct cable.
    var onWebSocket: ((WebSocket, String, Bool) -> Void)?

    /// Called on the main thread when the port is ours (true) or not (false).
    var onListening: ((Bool) -> Void)?

    // All on `queue`.
    private var listener: NWListener?
    private var wanted = false
    private var failures = 0
    private var lastLoggedFailure = ""
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var sockets: [ObjectIdentifier: WebSocket] = [:]

    init(port: UInt16, settings: Settings) {
        self.port = port
        self.settings = settings
    }

    /// Takes the port and keeps trying until it is free: after an account switch the other
    /// account's MacKVM needs a moment to let go of it.
    func start() {
        queue.async {
            guard !self.wanted else { return }
            self.wanted = true
            self.failures = 0
            self.lastLoggedFailure = ""
            self.open()
        }
    }

    /// Releases the port and drops every connection. Laptops see a lost connection, not an
    /// error message, so they reconnect by themselves to the copy of MacKVM that takes over.
    func stop() {
        queue.sync {
            guard self.wanted else { return }
            self.wanted = false
            self.listener?.cancel()
            self.listener = nil
            let sockets = self.sockets.values, connections = self.connections
            self.sockets.removeAll()
            self.connections.removeAll()
            let upgraded = Set(sockets.map { ObjectIdentifier($0.connection) })
            sockets.forEach { $0.abort() }
            for (id, connection) in connections where !upgraded.contains(id) { connection.forceCancel() }
            self.report(listening: false)
        }
    }

    private func open() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.serviceClass = .interactiveVideo
        let listener: NWListener
        do {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw KVMError.message("Invalid port \(port)") }
            listener = try NWListener(using: params, on: nwPort)
        } catch {
            retry(after: error)
            return
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                Log.info("Listening on port \(self.port)")
                self.failures = 0
                self.lastLoggedFailure = ""
                self.report(listening: true)
            case .failed(let error):
                listener.cancel()
                self.listener = nil
                self.report(listening: false)
                self.retry(after: error)
            default: break
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    /// Headless Macs have nobody to click an alert: log a problem once and keep trying.
    private func retry(after error: Error) {
        failures += 1
        let message: String
        if case .posix(.EADDRINUSE)? = error as? NWError {
            message = "Port \(port) is in use, probably by MacKVM in another account; waiting for it"
        } else {
            message = "Could not listen on port \(port): \(error); trying again"
        }
        if message != lastLoggedFailure {
            lastLoggedFailure = message
            Log.warn(message)
        }
        queue.asyncAfter(deadline: .now() + (failures < 60 ? 0.5 : 3)) { [weak self] in
            guard let self, self.wanted, self.listener == nil else { return }
            self.open()
        }
    }

    private func report(listening: Bool) {
        DispatchQueue.main.async { self.onListening?(listening) }
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        guard wanted else { connection.forceCancel(); return }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.connections.removeValue(forKey: id)
                self?.sockets.removeValue(forKey: id)
            default: break
            }
        }
        connection.start(queue: queue)
        readHead(connection, buffer: Data())
    }

    private func readHead(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = buffer.subdata(in: buffer.startIndex..<end.lowerBound)
                let rest = buffer.subdata(in: end.upperBound..<buffer.endIndex)
                guard let request = HTTPRequest.parse(head) else {
                    self.respond(connection, status: "400 Bad Request", type: "text/plain", body: Data("Bad request".utf8))
                    return
                }
                self.handle(request, connection: connection, leftover: rest)
            } else if isComplete || error != nil || buffer.count > 32 * 1024 {
                connection.cancel()
            } else {
                self.readHead(connection, buffer: buffer)
            }
        }
    }

    private func handle(_ request: HTTPRequest, connection: NWConnection, leftover: Data) {
        let peer = NetworkInfo.describe(connection.endpoint)
        let local = connection.currentPath?.localEndpoint
        let directLink = NetworkInfo.isDirectLink(peer: connection.endpoint, local: local)
        // The page and the Windows setup are static and harmless, so any network may fetch them
        // (that is how a laptop gets the installer the first time). Control needs a direct cable.
        if request.isWebSocketUpgrade && request.path == "/ws" {
            if !settings.allowAnyNetwork && !directLink {
                Log.warn("Rejected \(peer): not on a direct link (enable \"Allow connections from any network\" to permit)")
                respond(connection, status: "403 Forbidden", type: "text/html; charset=utf-8", body: Data(forbiddenPage(peer: peer).utf8))
                return
            }
            let accept = WebSocketFrameParser.acceptKey(for: request.headers["sec-websocket-key"] ?? "")
            let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
            let ws = WebSocket(connection: connection, queue: queue, leftover: leftover)
            sockets[ObjectIdentifier(connection)] = ws
            onWebSocket?(ws, peer, directLink)
            return
        }

        guard request.method == "GET" || request.method == "HEAD" else {
            respond(connection, status: "405 Method Not Allowed", type: "text/plain", body: Data("Method not allowed".utf8))
            return
        }

        let headOnly = request.method == "HEAD"
        switch request.path {
        case "/MacKVM-x64.exe", "/MacKVM-arm64.exe":
            let name = String(request.path.dropFirst())
            guard let body = WebAssets.windowsApp(name) else {
                respond(connection, status: "404 Not Found", type: "text/plain", body: Data("The Windows app is not included in this MacKVM build".utf8), headOnly: headOnly)
                return
            }
            respond(connection, status: "200 OK", type: "application/vnd.microsoft.portable-executable", body: body,
                    extraHeaders: ["Content-Disposition": "attachment; filename=\"MacKVM.exe\""], headOnly: headOnly)
        case "/MacKVM-Setup.cmd", "/Install-MacKVM.ps1", "/MacKVM.ps1":
            let name = String(request.path.dropFirst())
            let body: Data?
            switch name {
            case "MacKVM-Setup.cmd": body = WebAssets.windowsSetupCommand()
            case "Install-MacKVM.ps1": body = WebAssets.windowsInstaller()
            default: body = WebAssets.windowsLauncher()
            }
            guard let body else {
                respond(connection, status: "404 Not Found", type: "text/plain", body: Data("Windows scripts are missing from this MacKVM build".utf8), headOnly: headOnly)
                return
            }
            respond(connection, status: "200 OK", type: "application/octet-stream", body: body,
                    extraHeaders: ["Content-Disposition": "attachment; filename=\"\(name)\""], headOnly: headOnly)
        default:
            if let (data, type) = WebAssets.file(at: request.path) {
                respond(connection, status: "200 OK", type: type, body: data, headOnly: headOnly)
            } else {
                respond(connection, status: "404 Not Found", type: "text/plain", body: Data("Not found".utf8), headOnly: headOnly)
            }
        }
    }

    private func respond(_ connection: NWConnection, status: String, type: String, body: Data,
                         extraHeaders: [String: String] = [:], headOnly: Bool = false) {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n"
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var payload = Data(head.utf8)
        if !headOnly { payload.append(body) }
        connection.send(content: payload, completion: .contentProcessed { [queue] error in
            guard error == nil else { connection.cancel(); return }
            // Let the laptop close first. The side that closes first keeps the port busy for
            // 30 s (TIME_WAIT), and macOS then refuses it to MacKVM in another account.
            HTTPServer.waitForClose(connection)
            queue.asyncAfter(deadline: .now() + 2) { connection.cancel() }
        })
    }

    private static func waitForClose(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, isComplete, error in
            if isComplete || error != nil { connection.cancel() } else { waitForClose(connection) }
        }
    }

    private func forbiddenPage(peer: String) -> String {
        let port = self.port
        let links = NetworkInfo.ipv4Addresses().filter(\.isLinkLocal)
            .map { "<li><code>http://\($0.address):\(port)/</code> (\($0.displayName))</li>" }
            .joined()
        let list = links.isEmpty
            ? "<p>No direct link is active on the Mac right now. Connect the USB-C / Thunderbolt cable or the USB-C Ethernet adapters first.</p>"
            : "<p>Use the direct-link address instead:</p><ul>\(links)</ul>"
        return """
        <!doctype html><meta charset="utf-8"><title>MacKVM: not allowed</title>
        <body style="font:16px system-ui;max-width:42rem;margin:3rem auto;padding:0 1rem;color:#222">
        <h1>This Mac only accepts direct-link connections</h1>
        <p>Your computer (<code>\(peer)</code>) reached the Mac over a regular network. MacKVM sends keystrokes unencrypted, so by default it only accepts connections over a direct cable (self-assigned <code>169.254.x.x</code> addresses).</p>
        \(list)
        <p>To allow other networks, choose <b>Allow Connections from Any Network</b> in the MacKVM menu on the Mac, or run <code>defaults write dev.mackvm.MacKVM allowAnyNetwork -bool true</code> over SSH and restart MacKVM.</p>
        </body>
        """
    }
}

enum KVMError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        }
    }
}
