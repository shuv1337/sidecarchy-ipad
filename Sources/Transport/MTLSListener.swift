import Foundation
import Network
import Security

/// TLS 1.3 mutually-authenticated streaming listener (default TCP `:9443`, ALPN `sidecarchy-od/3`).
///
/// Authentication is exactly: TLS 1.3 `CertificateVerify` (performed by the TLS stack) plus a
/// constant-time comparison of `SHA-256(client leaf DER SPKI)` against the authorized sender pins.
/// No `SecTrustEvaluate*`, no CA roots, no validity-date checks.
final class MTLSListener: @unchecked Sendable {
    struct Configuration: Sendable {
        var port: NWEndpoint.Port = NWEndpoint.Port(rawValue: Wire.streamingPort)!
        var identity: DeviceIdentity
        var authorizedSenderPins: [SPKIFingerprint]
        var hello: HelloMessage
        var alpn: String = Wire.alpnStreaming
        /// Restrict to the loopback interface (used by tests).
        var loopbackOnly = false
    }

    static let name = "mTLS listener"

    let configuration: Configuration
    private let events: TransportEventHandler
    private let queue = DispatchQueue(label: "dev.shuv.sidecarchy.mtls")
    private var listener: NWListener?
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var sessions: [ObjectIdentifier: StreamSession] = [:]
    private let pins: PinSet

    init(configuration: Configuration, events: @escaping TransportEventHandler) {
        self.configuration = configuration
        self.events = events
        pins = PinSet(configuration.authorizedSenderPins)
    }

    /// Bound port once ready (useful when configured with `.any`).
    var port: UInt16? {
        queue.sync { listener?.port?.rawValue }
    }

    func start() throws {
        guard let localIdentity = configuration.identity.makeSecIdentity() else {
            throw KeychainError.cf("sec_identity_create", "could not wrap SecIdentity")
        }
        let events = self.events
        let tls = TLSProfile.options(
            identity: localIdentity,
            alpn: [configuration.alpn],
            requirePeerCertificate: true,
            verifyQueue: queue,
            verify: { [pins] verdict in
                switch verdict {
                case .authorized:
                    return true
                case .unauthorized(let fp):
                    let reason: RejectReason = pins.pins.isEmpty ? .noAuthorizedPins : .pinMismatch
                    events(.rejected(peer: "handshake", reason: reason, detail: "peer=\(fp.short)"))
                    return false
                case .noCertificate:
                    events(.rejected(peer: "handshake", reason: .noClientCertificate, detail: ""))
                    return false
                case .malformed(let why):
                    events(.rejected(peer: "handshake", reason: .malformedCertificate, detail: why))
                    return false
                }
            },
            pins: pins
        )
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        params.allowLocalEndpointReuse = false
        if configuration.loopbackOnly {
            params.requiredInterfaceType = .loopback
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: configuration.port)
        }
        let listener: NWListener
        if configuration.loopbackOnly {
            listener = try NWListener(using: params)
        } else {
            listener = try NWListener(using: params, on: configuration.port)
        }
        listener.stateUpdateHandler = { [weak self] state in
            self?.handleListenerState(state)
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        queue.sync { self.listener = listener }
        listener.start(queue: queue)
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for c in pending.values { c.cancel() }
            pending.removeAll()
            let active = Array(sessions.values)
            sessions.removeAll()
            for s in active { s.close("listener stopped") }
        }
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            events(.listenerReady(name: Self.name, port: listener?.port?.rawValue ?? 0))
        case .failed(let error), .waiting(let error):
            events(.listenerFailed(name: Self.name, detail: "\(error)"))
            listener?.cancel()
            listener = nil
        case .cancelled:
            events(.listenerStopped(name: Self.name))
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let peer = connection.endpoint.shortDescription
        pending[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                self.pending[id] = nil
                self.authenticated(connection, id: id, peer: peer)
            case .failed(let error), .waiting(let error):
                if self.pending.removeValue(forKey: id) != nil {
                    self.events(.rejected(peer: peer, reason: .tlsFailure, detail: "\(error)"))
                }
                connection.cancel()
            case .cancelled:
                self.pending[id] = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Post-handshake enforcement: TLS 1.3, exact negotiated ALPN, and (defense in depth) the pin again.
    private func authenticated(_ connection: NWConnection, id: ObjectIdentifier, peer: String) {
        guard let facts = TLSProfile.handshakeFacts(of: connection) else {
            reject(connection, peer: peer, .tlsFailure, "no TLS metadata")
            return
        }
        guard facts.isTLS13 else {
            reject(connection, peer: peer, .notTLS13, facts.tlsVersion)
            return
        }
        guard let alpn = facts.alpn, !alpn.isEmpty else {
            reject(connection, peer: peer, .alpnMissing, "")
            return
        }
        guard alpn == configuration.alpn else {
            reject(connection, peer: peer, .alpnMismatch, "negotiated \(alpn)")
            return
        }
        let fp: SPKIFingerprint
        switch TLSProfile.verdict(forLeafDER: facts.peerLeafDER, pins: pins) {
        case .authorized(let f):
            fp = f
        case .unauthorized(let f):
            reject(connection, peer: peer, .pinMismatch, "post-handshake peer=\(f.short)")
            return
        case .noCertificate:
            reject(connection, peer: peer, .noClientCertificate, "post-handshake")
            return
        case .malformed(let why):
            reject(connection, peer: peer, .malformedCertificate, why)
            return
        }
        events(.accepted(AcceptedHandshake(peer: peer, alpn: alpn, tlsVersion: facts.tlsVersion, cipherSuite: facts.cipherSuite, peerFingerprint: fp)))
        let session = StreamSession(
            connection: connection,
            peer: peer,
            hello: configuration.hello,
            queue: queue,
            events: events,
            onClose: { [weak self] in self?.sessions[id] = nil }
        )
        sessions[id] = session
        connection.stateUpdateHandler = { [weak session] state in
            switch state {
            case .failed(let error): session?.close("\(error)")
            case .cancelled: session?.close("cancelled")
            default: break
            }
        }
        session.start()
    }

    private func reject(_ connection: NWConnection, peer: String, _ reason: RejectReason, _ detail: String) {
        events(.rejected(peer: peer, reason: reason, detail: detail))
        connection.stateUpdateHandler = nil
        connection.forceCancel()
    }
}
