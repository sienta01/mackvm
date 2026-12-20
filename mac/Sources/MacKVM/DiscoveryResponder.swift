import Darwin
import Foundation

/// Lets the Windows launcher find this Mac without knowing its address.
///
/// The launcher broadcasts `MACKVM-DISCOVER 1` to UDP port 7878 (the same number as the
/// TCP port) on every interface. A direct cable has self-assigned addresses that change,
/// so this is how a laptop finds the Mac the moment the cable is plugged in. We answer with
/// a small JSON record. Like the TCP server, we only answer direct-link senders unless
/// "Allow Connections from Any Network" is on.
final class DiscoveryResponder {
    static let requestPrefix = "MACKVM-DISCOVER"

    let port: UInt16
    let settings: Settings

    private let queue = DispatchQueue(label: "mackvm.discovery")
    private var source: DispatchSourceRead?

    init(port: UInt16, settings: Settings) {
        self.port = port
        self.settings = settings
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw KVMError.message("Discovery socket: \(String(cString: strerror(errno)))") }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw KVMError.message("Discovery could not use UDP port \(port): \(message)")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.drain(fd) }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        Log.info("Answering MacKVM discovery on UDP port \(port)")
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    private func drain(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) }
            }
            guard count > 0 else { return }  // EWOULDBLOCK: nothing left
            let text = String(decoding: buffer[0..<count], as: UTF8.self)
            guard text.hasPrefix(DiscoveryResponder.requestPrefix) else { continue }

            let sender = UInt32(bigEndian: from.sin_addr.s_addr)
            let senderText = String(cString: inet_ntoa(from.sin_addr))
            guard settings.allowAnyNetwork || NetworkInfo.isDirectLinkIPv4(sender) else {
                Log.debug("Ignored discovery from \(senderText): not on a direct link")
                continue
            }
            let reply = DiscoveryResponder.reply(settings: settings, directLink: NetworkInfo.isDirectLinkIPv4(sender))
            _ = reply.withUnsafeBytes { bytes in
                withUnsafePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, bytes.baseAddress, bytes.count, 0, $0, length)
                    }
                }
            }
            Log.debug("Answered discovery from \(senderText)")
        }
    }

    static func reply(settings: Settings, directLink: Bool) -> Data {
        let info: [String: Any] = [
            "service": "mackvm",
            "version": ClientSession.protocolVersion,
            "name": Host.current().localizedName ?? "Mac",
            "host": NetworkInfo.bonjourHostName() ?? "",
            "port": Int(settings.port),
            "codeRequired": !directLink || settings.requireCodeOnDirectLink,
        ]
        return (try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys])) ?? Data()
    }
}
