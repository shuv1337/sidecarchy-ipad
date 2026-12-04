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
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out: [InterfaceAddress] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET)
            else { continue }
            let name = cString(entry.pointee.ifa_name)
            var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let text = buffer.withUnsafeBufferPointer { cString($0.baseAddress!) }
            if text.hasPrefix("169.254.") { continue }
            out.append(InterfaceAddress(interface: name, address: text, kind: isTailscale(text) ? .tailscale : .lan))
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
