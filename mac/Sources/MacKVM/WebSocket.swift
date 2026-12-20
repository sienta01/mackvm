import CryptoKit
import Foundation
import Network

struct WebSocketFrame: Equatable {
    let fin: Bool
    let opcode: UInt8
    let payload: Data
}

/// RFC 6455 framing. Server side: incoming frames must be masked, outgoing ones are not.
struct WebSocketFrameParser {
    enum ParseError: Error { case payloadTooLarge, unmaskedClientFrame }

    private var buffer: [UInt8] = []
    let maxPayload: Int

    init(maxPayload: Int = 4 << 20) {
        self.maxPayload = maxPayload
    }

    mutating func append(_ data: Data) {
        buffer.append(contentsOf: data)
    }

    /// Returns the next complete frame, or nil when more bytes are needed.
    mutating func next() throws -> WebSocketFrame? {
        guard buffer.count >= 2 else { return nil }
        let b0 = buffer[0], b1 = buffer[1]
        var length = UInt64(b1 & 0x7F)
        var offset = 2
        if length == 126 {
            guard buffer.count >= 4 else { return nil }
            length = UInt64(buffer[2]) << 8 | UInt64(buffer[3])
            offset = 4
        } else if length == 127 {
            guard buffer.count >= 10 else { return nil }
            length = 0
            for i in 0..<8 { length = length << 8 | UInt64(buffer[2 + i]) }
            offset = 10
        }
        guard length <= UInt64(maxPayload) else { throw ParseError.payloadTooLarge }
        guard b1 & 0x80 != 0 else { throw ParseError.unmaskedClientFrame }
        let count = Int(length)
        guard buffer.count >= offset + 4 + count else { return nil }

        let mask = (buffer[offset], buffer[offset + 1], buffer[offset + 2], buffer[offset + 3])
        offset += 4
        var payload = [UInt8](repeating: 0, count: count)
        buffer.withUnsafeBufferPointer { src in
            for i in 0..<count {
                let m: UInt8
                switch i & 3 {
                case 0: m = mask.0
                case 1: m = mask.1
                case 2: m = mask.2
                default: m = mask.3
                }
                payload[i] = src[offset + i] ^ m
            }
        }
        buffer.removeFirst(offset + count)
        return WebSocketFrame(fin: b0 & 0x80 != 0, opcode: b0 & 0x0F, payload: Data(payload))
    }

    /// An unmasked, final server frame.
    static func encode(opcode: UInt8, payload: Data) -> Data {
        var header = Data([0x80 | opcode])
        let n = payload.count
        if n < 126 {
            header.append(UInt8(n))
        } else if n <= 0xFFFF {
            header.append(126)
            header.append(UInt8(n >> 8))
            header.append(UInt8(n & 0xFF))
        } else {
            header.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                header.append(UInt8((UInt64(n) >> UInt64(shift)) & 0xFF))
            }
        }
        return header + payload
    }

    static func acceptKey(for clientKey: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((clientKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        return Data(digest).base64EncodedString()
    }
}

/// A server-side WebSocket on top of an NWConnection. All state lives on `queue`;
/// the send methods may be called from any thread.
final class WebSocket {
    let connection: NWConnection
    let queue: DispatchQueue

    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: (() -> Void)?

    private var parser = WebSocketFrameParser()
    private var fragmentOpcode: UInt8 = 0
    private var fragments = Data()
    private var closed = false

    init(connection: NWConnection, queue: DispatchQueue, leftover: Data) {
        self.connection = connection
        self.queue = queue
        parser.append(leftover)
    }

    func start() {
        queue.async {
            self.drain()
            self.receive()
        }
    }

    func sendText(_ text: String) { send(opcode: 0x1, payload: Data(text.utf8)) }
    func sendBinary(_ data: Data) { send(opcode: 0x2, payload: data) }

    func sendJSON(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        sendText(text)
    }

    func close() {
        queue.async {
            guard !self.closed else { return }
            self.write(opcode: 0x8, payload: Data([0x03, 0xE8]))  // 1000 normal closure
            self.shutdown()
        }
    }

    /// Drops the connection at once, with a reset instead of a graceful close, so that it does
    /// not keep the port busy for another account's MacKVM. Call on `queue`.
    func abort() {
        guard !closed else { return }
        write(opcode: 0x8, payload: Data([0x03, 0xE9]))  // 1001 going away
        closed = true
        let connection = self.connection
        connection.send(content: nil, completion: .contentProcessed { _ in connection.forceCancel() })
        queue.asyncAfter(deadline: .now() + 0.2) { connection.forceCancel() }
        finish()
    }

    // MARK: - Private (on queue)

    private func send(opcode: UInt8, payload: Data) {
        queue.async { self.write(opcode: opcode, payload: payload) }
    }

    private func write(opcode: UInt8, payload: Data) {
        guard !closed else { return }
        let frame = WebSocketFrameParser.encode(opcode: opcode, payload: payload)
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            if let error, let self {
                Log.debug("WebSocket send failed: \(error)")
                self.queue.async { self.shutdown() }
            }
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                self.parser.append(data)
                self.drain()
            }
            if isComplete || error != nil {
                self.shutdown()
            } else if !self.closed {
                self.receive()
            }
        }
    }

    private func drain() {
        do {
            while !closed, let frame = try parser.next() {
                handle(frame)
            }
        } catch {
            Log.warn("WebSocket protocol error: \(error)")
            shutdown()
        }
    }

    private func handle(_ frame: WebSocketFrame) {
        switch frame.opcode {
        case 0x0:
            fragments.append(frame.payload)
            if frame.fin {
                deliver(opcode: fragmentOpcode, payload: fragments)
                fragments = Data()
            }
        case 0x1, 0x2:
            if frame.fin {
                deliver(opcode: frame.opcode, payload: frame.payload)
            } else {
                fragmentOpcode = frame.opcode
                fragments = frame.payload
            }
        case 0x8:
            write(opcode: 0x8, payload: frame.payload.prefix(2))
            shutdown()
        case 0x9:
            write(opcode: 0xA, payload: frame.payload)
        default:
            break
        }
    }

    private func deliver(opcode: UInt8, payload: Data) {
        if opcode == 0x1 {
            if let text = String(data: payload, encoding: .utf8) { onText?(text) }
        } else {
            onBinary?(payload)
        }
    }

    private func shutdown() {
        guard !closed else { return }
        closed = true
        let connection = self.connection
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
        // Safety net in case the final send never completes.
        queue.asyncAfter(deadline: .now() + 2) { connection.cancel() }
        finish()
    }

    private func finish() {
        let callback = onClose
        onText = nil
        onBinary = nil
        onClose = nil
        callback?()
    }
}
