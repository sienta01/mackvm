import Darwin
import Foundation

/// Lets the Windows launcher find this Mac without knowing its address.
///
/// The launcher broadcasts `MACKVM-DISCOVER 1` to UDP port 7878 (the same number as the
/// TCP port) on every interface. A direct cable has self-assigned addresses that change,
/// so this is how a laptop finds the Mac the moment the cable is plugged in. We answer with
/// a small JSON record. Like the TCP server, we only answer direct-link senders unless
/// "Allow Connections from Any Network" is on.
///
/// Answers leave through the interface the request arrived on. Several interfaces can have a
/// 169.254.x.x address at once (the cable, an iPhone over USB, Wi-Fi), and the routing table
/// sends that whole range to only one of them, usually the one with internet access.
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
        DiscoveryResponder.reportArrivalInterface(fd)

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
        while let request = DiscoveryResponder.receive(fd) {
            let text = String(decoding: request.data, as: UTF8.self)
            guard text.hasPrefix(DiscoveryResponder.requestPrefix) else { continue }

            let sender = UInt32(bigEndian: request.sender.sin_addr.s_addr)
            let senderText = String(cString: inet_ntoa(request.sender.sin_addr))
            guard settings.allowAnyNetwork || NetworkInfo.isDirectLinkIPv4(sender) else {
                Log.debug("Ignored discovery from \(senderText): not on a direct link")
                continue
            }
            let reply = DiscoveryResponder.reply(settings: settings, directLink: NetworkInfo.isDirectLinkIPv4(sender))
            if DiscoveryResponder.send(reply, to: request.sender, interface: request.interface, from: fd) {
                Log.debug("Answered discovery from \(senderText) on interface \(request.interface)")
            } else {
                Log.debug("Could not answer discovery from \(senderText) on interface \(request.interface): \(String(cString: strerror(errno)))")
            }
        }
    }

    // MARK: - Datagrams with their interface

    struct Datagram {
        let data: Data
        let sender: sockaddr_in
        /// Index of the interface it arrived on; 0 if unknown.
        let interface: UInt32
    }

    /// Makes `receive` report the interface each datagram arrived on.
    static func reportArrivalInterface(_ fd: Int32) {
        var yes: Int32 = 1
        if setsockopt(fd, IPPROTO_IP, IP_PKTINFO, &yes, socklen_t(MemoryLayout<Int32>.size)) != 0 {
            Log.warn("Discovery cannot tell interfaces apart: \(String(cString: strerror(errno)))")
        }
    }

    /// The next waiting datagram, or nil when there is none.
    static func receive(_ fd: Int32) -> Datagram? {
        var sender = sockaddr_in()
        var data = [UInt8](repeating: 0, count: 256)
        var control = [UInt8](repeating: 0, count: 128)
        var controlLength = 0
        let count = withUnsafeMutablePointer(to: &sender) { name in
            data.withUnsafeMutableBytes { bytes in
                control.withUnsafeMutableBytes { ancillary in
                    var part = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
                    return withUnsafeMutablePointer(to: &part) { parts in
                        var message = msghdr(msg_name: name, msg_namelen: socklen_t(MemoryLayout<sockaddr_in>.size),
                                             msg_iov: parts, msg_iovlen: 1,
                                             msg_control: ancillary.baseAddress, msg_controllen: socklen_t(ancillary.count),
                                             msg_flags: 0)
                        let count = recvmsg(fd, &message, 0)
                        controlLength = Int(message.msg_controllen)
                        return count
                    }
                }
            }
        }
        guard count >= 0 else { return nil }
        return Datagram(data: Data(data[0..<count]), sender: sender,
                        interface: arrivalInterface(control[0..<min(controlLength, control.count)]))
    }

    /// Sends through the given interface, whatever the routing table says (0: let it decide).
    static func send(_ data: Data, to address: sockaddr_in, interface: UInt32, from fd: Int32) -> Bool {
        var address = address
        // The CMSG_ macros are not available in Swift: a header, then its value, 4-byte aligned.
        let header = cmsghdr(cmsg_len: socklen_t(MemoryLayout<cmsghdr>.size + MemoryLayout<in_pktinfo>.size),
                             cmsg_level: IPPROTO_IP, cmsg_type: IP_PKTINFO)
        let info = in_pktinfo(ipi_ifindex: interface, ipi_spec_dst: in_addr(), ipi_addr: in_addr())
        var control = withUnsafeBytes(of: header) { Data($0) } + withUnsafeBytes(of: info) { Data($0) }
        var data = data
        let sent = withUnsafeMutablePointer(to: &address) { name in
            data.withUnsafeMutableBytes { bytes in
                control.withUnsafeMutableBytes { ancillary in
                    var part = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
                    return withUnsafeMutablePointer(to: &part) { parts in
                        var message = msghdr(msg_name: name, msg_namelen: socklen_t(MemoryLayout<sockaddr_in>.size),
                                             msg_iov: parts, msg_iovlen: 1,
                                             msg_control: interface == 0 ? nil : ancillary.baseAddress,
                                             msg_controllen: interface == 0 ? 0 : socklen_t(ancillary.count),
                                             msg_flags: 0)
                        return sendmsg(fd, &message, 0)
                    }
                }
            }
        }
        return sent == data.count
    }

    private static func arrivalInterface(_ control: ArraySlice<UInt8>) -> UInt32 {
        let headerSize = MemoryLayout<cmsghdr>.size
        return control.withUnsafeBytes { bytes in
            var offset = 0
            while offset + headerSize <= bytes.count {
                let header = bytes.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self)
                let length = Int(header.cmsg_len)
                guard length >= headerSize, offset + length <= bytes.count else { return 0 }
                if header.cmsg_level == IPPROTO_IP, header.cmsg_type == IP_PKTINFO,
                   length >= headerSize + MemoryLayout<in_pktinfo>.size {
                    return bytes.loadUnaligned(fromByteOffset: offset + headerSize, as: in_pktinfo.self).ipi_ifindex
                }
                offset += (length + 3) & ~3
            }
            return 0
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
