import Foundation

protocol ClientSessionDelegate: AnyObject {
    /// The following callbacks arrive on the network queue.
    func sessionDidAuthenticate(_ session: ClientSession, screen: ClientScreen)
    func sessionDidClose(_ session: ClientSession)
    func session(_ session: ClientSession, didReceiveControl message: [String: Any])
    func session(_ session: ClientSession, didReceiveInput data: Data)
    func session(_ session: ClientSession, didAcknowledge sequence: UInt32)
}

/// One browser connection. Unauthenticated until it sends a `hello` with the access code.
///
/// Wire format (all integers little-endian):
///   server -> client, text:   JSON control messages ({"t": "welcome" | "video-config" | "streaming" | "status" | "pong" | "clipboard" | "error", ...})
///   server -> client, binary: 0x01 video  [flags u8 (bit0 keyframe)] [seq u32] [timestamp µs f64] [AVCC H.264]
///                             0x02 audio  [channels u8] [sample rate u32] [reserved u32] [Int16 PCM interleaved]
///   client -> server, text:   JSON ({"t": "hello" | "keyframe" | "ping" | "clipboard" | "release-all"})
///   client -> server, binary: InputMessage (see InputInjector.swift) and 0x20 ack [seq u32]
final class ClientSession {
    static let protocolVersion = 1

    let ws: WebSocket
    let peer: String
    /// Arrived over a direct cable (link-local or Thunderbolt Bridge).
    let directLink: Bool
    weak var delegate: ClientSessionDelegate?
    private(set) var clientName = "Browser"

    private let settings: Settings
    private var authenticated = false  // network queue only

    private let lock = NSLock()
    private var _isActive = false
    /// Only the active session may control the Mac.
    var isActive: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _isActive }
        set { lock.lock(); _isActive = newValue; lock.unlock() }
    }

    init(ws: WebSocket, peer: String, directLink: Bool, settings: Settings) {
        self.ws = ws
        self.peer = peer
        self.directLink = directLink
        self.settings = settings
    }

    func start() {
        ws.onText = { [self] text in handleText(text) }
        ws.onBinary = { [self] data in handleBinary(data) }
        ws.onClose = { [self] in
            Log.info("Client \(peer) disconnected")
            delegate?.sessionDidClose(self)
        }
        ws.start()
    }

    // MARK: - Sending

    func send(_ message: [String: Any]) {
        ws.sendJSON(message)
    }

    func sendVideo(sequence: UInt32, frame: VideoEncoder.Frame) {
        var packet = Data(capacity: 14 + frame.data.count)
        packet.append(0x01)
        packet.append(frame.isKeyframe ? 1 : 0)
        withUnsafeBytes(of: sequence.littleEndian) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: frame.timestampMicros.bitPattern.littleEndian) { packet.append(contentsOf: $0) }
        packet.append(frame.data)
        ws.sendBinary(packet)
    }

    func sendAudio(_ pcm: Data, sampleRate: Int, channels: Int) {
        var packet = Data(capacity: 10 + pcm.count)
        packet.append(0x02)
        packet.append(UInt8(channels))
        withUnsafeBytes(of: UInt32(sampleRate).littleEndian) { packet.append(contentsOf: $0) }
        packet.append(contentsOf: [0, 0, 0, 0])
        packet.append(pcm)
        ws.sendBinary(packet)
    }

    /// `code` lets the client react, e.g. "code-required" shows the access-code field.
    func close(reason: String? = nil, code: String? = nil) {
        if let reason {
            var message: [String: Any] = ["t": "error", "message": reason]
            if let code { message["reason"] = code }
            send(message)
        }
        ws.close()
    }

    // MARK: - Receiving (network queue)

    private func handleText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = message["t"] as? String else { return }

        if !authenticated {
            guard type == "hello" else { return }
            authenticate(message)
            return
        }
        delegate?.session(self, didReceiveControl: message)
    }

    private func authenticate(_ hello: [String: Any]) {
        if AuthThrottle.isLockedOut() {
            Log.warn("Rejected \(peer): too many wrong access codes, try again in a minute")
            close(reason: "Too many wrong access codes. Wait a minute and try again.")
            return
        }
        let code = (hello["code"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let codeNeeded = !directLink || settings.requireCodeOnDirectLink
        if codeNeeded && code.isEmpty {
            Log.info("Client \(peer) needs the access code (\(directLink ? "required on direct cables" : "not a direct cable"))")
            close(reason: directLink
                  ? "This Mac asks for its access code. The code is shown in the MacKVM menu on the Mac."
                  : "This connection is not over a direct cable, so the Mac's access code is needed. It is shown in the MacKVM menu on the Mac.",
                  code: "code-required")
            return
        }
        if codeNeeded && !ClientSession.constantTimeEquals(code, settings.accessCode) {
            AuthThrottle.recordFailure()
            Log.warn("Rejected \(peer): wrong access code")
            // Slow down guessing.
            ws.queue.asyncAfter(deadline: .now() + 1) {
                self.close(reason: "Wrong access code. The code is shown in the MacKVM menu on the Mac.", code: "wrong-code")
            }
            return
        }
        func int(_ key: String) -> Int? { (hello[key] as? NSNumber)?.intValue }
        guard let width = int("width"), let height = int("height"),
              (320...16384).contains(width), (200...16384).contains(height) else {
            close(reason: "The client did not report a valid screen size.")
            return
        }
        let scale = min(max((hello["scale"] as? NSNumber)?.doubleValue ?? 1, 0.5), 4)
        clientName = String((hello["name"] as? String ?? "Browser").prefix(80))
        authenticated = true
        Log.info("Client \(peer) (\(clientName)) \(codeNeeded ? "authenticated with the access code" : "accepted over a direct cable"), screen \(width)x\(height) @ \(scale)x")
        send([
            "t": "welcome",
            "version": ClientSession.protocolVersion,
            "host": Host.current().localizedName ?? "Mac",
        ])
        delegate?.sessionDidAuthenticate(self, screen: ClientScreen(pixelWidth: width, pixelHeight: height, scale: scale))
    }

    private func handleBinary(_ data: Data) {
        guard authenticated, isActive, let first = data.first else { return }
        if first == InputMessage.ack.rawValue {
            guard data.count >= 5 else { return }
            let b = [UInt8](data.prefix(5))
            let seq = UInt32(b[1]) | UInt32(b[2]) << 8 | UInt32(b[3]) << 16 | UInt32(b[4]) << 24
            delegate?.session(self, didAcknowledge: seq)
        } else {
            delegate?.session(self, didReceiveInput: data)
        }
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var diff = UInt8(x.count == y.count ? 0 : 1)
        for i in 0..<max(x.count, y.count) {
            diff |= (i < x.count ? x[i] : 0) ^ (i < y.count ? y[i] : 0)
        }
        return diff == 0
    }
}

/// After 5 wrong codes in a minute, refuse all attempts until the minute has passed.
/// Only touched from the network queue.
private enum AuthThrottle {
    static var failures: [Date] = []

    static func isLockedOut() -> Bool {
        let cutoff = Date().addingTimeInterval(-60)
        failures.removeAll { $0 < cutoff }
        return failures.count >= 5
    }

    static func recordFailure() {
        failures.append(Date())
    }
}
