import Darwin
import Foundation

/// IPv4 addresses on this device, split into LAN vs Tailscale (CGNAT `100.64.0.0/10`).
struct InterfaceAddress: Hashable, Sendable, Identifiable {
    enum Kind: String, Sendable { case lan = "LAN", tailscale = "Tailscale" }
    let interface: String
    let address: String
    let kind: Kind

    var id: String { "\(interface)/\(address)" }
}

enum NetworkInterfaces {
    static func ipv4Addresses() -> [InterfaceAddress] {
        addresses(family: AF_INET)
    }

    static func manualEndpoints(port: UInt16) -> [String] {
        let endpoints = ipv4Addresses().map { "\($0.address):\(port)" }
            + addresses(family: AF_INET6).map { "[\($0.address)]:\(port)" }
        var seen = Set<String>()
        return endpoints.filter { seen.insert($0).inserted }
    }

    private static func addresses(family: Int32) -> [InterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out: [InterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == UInt8(family)
            else { continue }
            let name = cString(entry.pointee.ifa_name)
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            // The Darwin socket address carries the address length and family.
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = buffer.withUnsafeBufferPointer { cString($0.baseAddress!) }
            // A scoped IPv6 link-local address needs a zone on the *Linux* host; the iPad's
            // interface scope isn't usable there. ULA and global IPv6 addresses need no scope.
            if text.hasPrefix("169.254.") || text.contains("%") { continue }
            let tailscale = isTailscale(text) || text.hasPrefix("fd7a:115c:a1e0:")
            out.append(InterfaceAddress(interface: name, address: text, kind: tailscale ? .tailscale : .lan))
        }
        return out.sorted { ($0.kind == .lan ? 0 : 1, $0.interface) < ($1.kind == .lan ? 0 : 1, $1.interface) }
    }

    private static func cString(_ p: UnsafePointer<CChar>) -> String {
        let bytes = UnsafeBufferPointer(start: p, count: strlen(p))
        return String(decoding: bytes.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// `100.64.0.0/10`.
    static func isTailscale(_ ipv4: String) -> Bool {
        let parts = ipv4.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 100 && (parts[1] & 0xC0) == 0x40
    }
}
