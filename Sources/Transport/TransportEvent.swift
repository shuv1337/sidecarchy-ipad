import Foundation

enum RejectReason: String, Sendable {
    case noAuthorizedPins = "no authorized sender pins"
    case pinMismatch = "client SPKI not pinned"
    case noClientCertificate = "no client certificate"
    case malformedCertificate = "malformed client certificate"
    case chainNotSingleLeaf = "client chain is not a single self-signed leaf"
    case notP256SPKI = "client SPKI is not the 91-byte P-256 profile"
    case alpnMissing = "ALPN missing"
    case alpnMismatch = "ALPN mismatch"
    case notTLS13 = "not TLS 1.3"
    case tlsFailure = "TLS handshake failed"
    case tooManyPendingHandshakes = "too many pending TLS handshakes"
    case handshakeTimeout = "TLS handshake deadline exceeded"
}

struct AcceptedHandshake: Sendable {
    let peer: String
    let alpn: String
    let tlsVersion: String
    let cipherSuite: String
    let peerFingerprint: SPKIFingerprint
}

enum TransportEvent: Sendable {
    case listenerReady(name: String, port: UInt16)
    case listenerFailed(name: String, detail: String)
    case listenerStopped(name: String)
    case accepted(AcceptedHandshake)
    case loopbackConnection(peer: String)
    case rejected(peer: String, reason: RejectReason, detail: String)
    case controlFrame(peer: String, type: String, summary: String)
    case videoFrame(peer: String, bytes: Int, count: Int)
    case closed(peer: String, detail: String)

    enum Severity: Sendable { case info, success, warning, failure }

    var severity: Severity {
        switch self {
        case .listenerReady, .listenerStopped, .controlFrame, .videoFrame, .closed: return .info
        case .accepted, .loopbackConnection: return .success
        case .rejected: return .warning
        case .listenerFailed: return .failure
        }
    }

    var logLine: String {
        switch self {
        case .listenerReady(let name, let port): return "\(name) listening on :\(port)"
        case .listenerFailed(let name, let detail): return "\(name) failed closed: \(detail)"
        case .listenerStopped(let name): return "\(name) stopped"
        case .accepted(let h):
            return "ACCEPT \(h.peer) \(h.tlsVersion) ALPN=\(h.alpn) cipher=\(h.cipherSuite) peer=\(h.peerFingerprint.short)"
        case .loopbackConnection(let peer): return "USB loopback connection from \(peer)"
        case .rejected(let peer, let reason, let detail):
            return "REJECT \(peer): \(reason.rawValue)\(detail.isEmpty ? "" : " — \(detail)")"
        case .controlFrame(let peer, let type, let summary): return "\(peer) ← \(type) \(summary)"
        case .videoFrame(let peer, let bytes, let count): return "\(peer) ← video AU #\(count) (\(bytes) B)"
        case .closed(let peer, let detail): return "closed \(peer)\(detail.isEmpty ? "" : ": \(detail)")"
        }
    }
}

typealias TransportEventHandler = @Sendable (TransportEvent) -> Void
