import Foundation
import Network
import SystemConfiguration

struct InterfaceAddress {
    let interface: String
    let displayName: String
    let address: String
    /// Self-assigned (169.254.x.x) or on a Thunderbolt Bridge: an address of a direct cable.
    let isLinkLocal: Bool
}

enum NetworkInfo {
    /// IPv4 addresses of active interfaces (excluding loopback), direct links first.
    static func ipv4Addresses() -> [InterfaceAddress] {
        var result: [InterfaceAddress] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        let names = interfaceDisplayNames()
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ifa.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: host)
            let display = names[name] ?? (name.hasPrefix("bridge") ? "Thunderbolt Bridge" : name)
            result.append(InterfaceAddress(interface: name, displayName: display, address: address,
                                           isLinkLocal: address.hasPrefix("169.254.") || name.hasPrefix("bridge")))
        }
        return result.sorted { ($0.isLinkLocal ? 0 : 1, $0.interface) < ($1.isLinkLocal ? 0 : 1, $1.interface) }
    }

    /// "Mac-mini.local" style Bonjour name, which Windows 10+ resolves over mDNS.
    static func bonjourHostName() -> String? {
        guard let name = SCDynamicStoreCopyLocalHostName(nil) as String?, !name.isEmpty else { return nil }
        return name + ".local"
    }

    private static func interfaceDisplayNames() -> [String: String] {
        var map: [String: String] = [:]
        guard let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return map }
        for iface in all {
            if let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
               let display = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String? {
                map[bsd] = display
            }
        }
        return map
    }

    /// A connection over a direct cable: the peer is loopback or link-local (169.254.0.0/16,
    /// fe80::/10, what a cable uses when neither side runs DHCP), or it arrived on a
    /// Thunderbolt Bridge interface (which may have a static address such as 192.168.2.1).
    static func isDirectLink(peer: NWEndpoint, local: NWEndpoint?) -> Bool {
        if isLinkLocalOrLoopback(peer) { return true }
        if let local, let name = interfaceName(for: local), name.hasPrefix("bridge") { return true }
        return false
    }

    static func isLinkLocalOrLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a):
            return a.isLoopback || a.isLinkLocal
        case .ipv6(let a):
            if let v4 = a.asIPv4 { return v4.isLoopback || v4.isLinkLocal }
            return a.isLoopback || a.isLinkLocal
        default:
            return false
        }
    }

    /// The same rule for a raw IPv4 sender (host byte order), used by UDP discovery: loopback,
    /// link-local, or inside the subnet of a Thunderbolt Bridge interface.
    static func isDirectLinkIPv4(_ address: UInt32) -> Bool {
        if address >> 24 == 127 || address >> 16 == 0xA9FE { return true }  // 127/8, 169.254/16
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard String(cString: ifa.ifa_name).hasPrefix("bridge"),
                  let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  let nm = ifa.ifa_netmask else { continue }
            let local = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if mask != 0 && local & mask == address & mask { return true }
        }
        return false
    }

    /// The BSD name ("bridge0", "en5", ...) of the interface that owns a local address.
    static func interfaceName(for endpoint: NWEndpoint) -> String? {
        let address = describe(endpoint).split(separator: "%").first.map(String.init) ?? ""
        guard !address.isEmpty else { return nil }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = ptr.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) || sa.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let candidate = String(cString: host).split(separator: "%").first.map(String.init) ?? ""
            if candidate == address { return String(cString: ptr.pointee.ifa_name) }
        }
        return nil
    }

    static func describe(_ endpoint: NWEndpoint) -> String {
        guard case let .hostPort(host, _) = endpoint else { return "\(endpoint)" }
        switch host {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a):
            if let v4 = a.asIPv4 { return "\(v4)" }
            return "\(a)"
        case .name(let n, _): return n
        @unknown default: return "\(host)"
        }
    }
}
