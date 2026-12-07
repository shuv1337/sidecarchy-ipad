import Foundation
import Network
import Security

/// TLS 1.3 mutually-authenticated streaming listener (default TCP `:9443`, ALPN `sidecarchy-od/3`).
///
/// Authentication is exactly: TLS 1.3 `CertificateVerify` (performed by the TLS stack) plus a
/// constant-time comparison of `SHA-256(client leaf DER SPKI)` against the authorized sender pins,
/// where the peer must present exactly one leaf with the 91-byte P-256 SPKI profile.
/// No `SecTrustEvaluate*`, no CA roots, no validity-date checks.
final class MTLSListener: @unchecked Sendable {
    struct Configuration: Sendable {
        var port: NWEndpoint.Port = NWEndpoint.Port(rawValue: Wire.streamingPort)!
        var identity: DeviceIdentity
        var authorizedSenderPins: [SPKIFingerprint]
        /// Display geometry and descriptive fields. The listener always overwrites `id` with the
        /// identity's derived ID and `pv` with `3` (WIRE-PROTOCOL.md §4.1); see `streamingHello`.
        var hello: HelloMessage
        var advertisedName: String?
        /// Restrict to the loopback interface (used by tests).
        var loopbackOnly = false
        /// At most this many accepted connections may be mid-handshake at once; further
        /// connections are cancelled immediately (Rev 3: 4).
        var maxPendingHandshakes = MTLSListener.defaultMaxPendingHandshakes
        /// A connection that has not completed TLS 1.3 + pin verification within this long is
        /// cancelled (Rev 3: 5 s).
        var handshakeTimeout: TimeInterval = MTLSListener.defaultHandshakeTimeout
    }

    static let defaultMaxPendingHandshakes = 4
    static let defaultHandshakeTimeout: TimeInterval = 5

    static let name = "mTLS listener"
    /// The only ALPN this listener offers or accepts. Deliberately not configurable.
    static let alpn = Wire.alpnStreaming
    static let serviceType = "_sidecarchy._tcp"

    /// Low-latency TCP options (`TCP_NODELAY`) so small outbound control, ACK, ping, and input
    /// frames flush immediately rather than waiting on Nagle's algorithm.
    static func tcpOptions() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return tcp
    }

    static func parameters(tls: NWProtocolTLS.Options, port: NWEndpoint.Port, loopbackOnly: Bool) -> NWParameters {
        let params = NWParameters(tls: tls, tcp: tcpOptions())
        params.allowLocalEndpointReuse = false
        if loopbackOnly {
            params.requiredInterfaceType = .loopback
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        }
        return params
    }

    static func service(name: String, receiverID: String) -> NWListener.Service {
        NWListener.Service(
            name: PairingNames.device(name), type: serviceType,
            txtRecord: NWTXTRecord(["v": "1", "pv": "\(Wire.protocolVersion)", "tls": "1", "id": receiverID])
        )
    }

    let configuration: Configuration
    /// The exact `hello` sent on every accepted session.
    let streamingHello: HelloMessage
    private let events: TransportEventHandler
    private let queue: DispatchQueue
    /// Decides whether an authenticated peer becomes a display session or is told `busy`.
    /// Nil keeps the Phase 0 behavior (every authenticated peer gets its own logging session).
    private let admission: SessionAdmissionHandler?
    private var pins: PinSet
    private var advertisedName: String?

    // State below is confined to `queue`.
    /// Bumped on every `start()`/`stop()`; callbacks from an older generation are discarded.
    private var generation: UInt64 = 0
    private var listener: NWListener?
    /// Every accepted connection from `newConnectionHandler` until it is authenticated or dropped.
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var sessions: [ObjectIdentifier: StreamSession] = [:]

    /// - Parameter queue: serial queue for the listener, its connections, and sessions. Must not be
    ///   the caller's queue when calling `start()`/`stop()`/`port` (they `sync` onto it).
    init(
        configuration: Configuration,
        queue: DispatchQueue? = nil,
        admission: SessionAdmissionHandler? = nil,
        events: @escaping TransportEventHandler
    ) {
        self.configuration = configuration
        self.queue = queue ?? DispatchQueue(label: "dev.shuv.sidecarchy.mtls")
        self.admission = admission
        self.events = events
        pins = PinSet(configuration.authorizedSenderPins)
        advertisedName = configuration.advertisedName
        streamingHello = configuration.hello.stampedForStreaming(receiverID: configuration.identity.deviceID)
    }

    /// Bound port once ready (useful when configured with `.any`).
    var port: UInt16? {
        queue.sync { listener?.port?.rawValue }
    }

    /// Number of connections that have been accepted but not yet authenticated or dropped.
    var trackedConnectionCount: Int {
        queue.sync { pending.count + sessions.count }
    }

    /// Connections accepted but still mid-handshake.
    var pendingHandshakeCount: Int {
        queue.sync { pending.count }
    }

    /// True while an `NWListener` exists (not stopped, not failed closed).
    var isListening: Bool {
        queue.sync { listener != nil }
    }

    func start() throws {
        guard let localIdentity = configuration.identity.makeSecIdentity() else {
            throw KeychainError.cf("sec_identity_create", "could not wrap SecIdentity")
        }
        try queue.sync {
            stopLocked()
            generation &+= 1
            let gen = generation
            let tls = TLSProfile.options(
                identity: localIdentity,
                alpn: [Self.alpn],
                requirePeerCertificate: true,
                verifyQueue: queue,
                verify: { [weak self] verdict in
                    // Runs on `queue`.
                    guard let self, self.generation == gen else { return false }
                    return self.handshakeVerdict(verdict)
                },
                pins: { [weak self] in self?.pins ?? PinSet([]) }
            )
            let params = Self.parameters(tls: tls, port: configuration.port, loopbackOnly: configuration.loopbackOnly)
            let listener: NWListener
            if configuration.loopbackOnly {
                listener = try NWListener(using: params)
            } else {
                listener = try NWListener(using: params, on: configuration.port)
                listener.service = makeService()
            }
            listener.stateUpdateHandler = { [weak self] state in
                self?.handleListenerState(state, generation: gen)
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection, generation: gen)
            }
            self.listener = listener
            listener.start(queue: queue)
        }
    }

    /// Stops listening and immediately cancels every pending (mid-handshake) and active connection.
    func stop() {
        queue.sync { stopLocked() }
    }

    /// The controller retains its active session until the final frame flushes.
    func stop(closing activeSession: @escaping @Sendable () -> StreamSession?) {
        queue.sync {
            let active = activeSession()
            stopLocked(keeping: active)
            active?.sendThenClose(ControlMessage.simple("closing"), reason: "encrypted Wi-Fi disabled")
        }
    }

    func updatePins(_ updated: [SPKIFingerprint], revoking revoked: SPKIFingerprint?) {
        queue.sync {
            pins = PinSet(updated)
            if let revoked {
                for session in Array(sessions.values) where session.info.fingerprint == revoked {
                    session.sendThenClose(ControlMessage.simple("closing"), reason: "computer unpaired")
                }
            }
        }
    }

    func updateAdvertisedName(_ name: String) {
        queue.sync {
            advertisedName = name
            if !configuration.loopbackOnly { listener?.service = makeService() }
        }
    }

    private func makeService() -> NWListener.Service? {
        advertisedName.map { Self.service(name: $0, receiverID: configuration.identity.deviceID) }
    }

    private func stopLocked(keeping preserved: StreamSession? = nil) {
        generation &+= 1
        listener?.cancel()
        listener = nil
        let inFlight = Array(pending.values)
        pending.removeAll()
        for c in inFlight {
            c.stateUpdateHandler = nil
            c.forceCancel()
        }
        let active = Array(sessions.values)
        sessions.removeAll()
        for s in active where s !== preserved { s.close("listener stopped") }
    }

    private func handshakeVerdict(_ verdict: PeerVerdict) -> Bool {
        switch verdict {
        case .authorized:
            return true
        case .unauthorized(let fp):
            let reason: RejectReason = pins.pins.isEmpty ? .noAuthorizedPins : .pinMismatch
            events(.rejected(peer: "handshake", reason: reason, detail: "peer=\(fp.short)"))
        case .noCertificate:
            events(.rejected(peer: "handshake", reason: .noClientCertificate, detail: ""))
        case .chainNotSingleLeaf(let n):
            events(.rejected(peer: "handshake", reason: .chainNotSingleLeaf, detail: "\(n) certificates"))
        case .notP256SPKI(let n):
            events(.rejected(peer: "handshake", reason: .notP256SPKI, detail: "SPKI \(n) bytes"))
        case .malformed(let why):
            events(.rejected(peer: "handshake", reason: .malformedCertificate, detail: why))
        }
        return false
    }

    private func handleListenerState(_ state: NWListener.State, generation gen: UInt64) {
        if case .cancelled = state {
            events(.listenerStopped(name: Self.name))
            return
        }
        guard gen == generation else { return }
        switch state {
        case .ready:
            events(.listenerReady(name: Self.name, port: listener?.port?.rawValue ?? 0))
        case .failed(let error), .waiting(let error):
            events(.listenerFailed(name: Self.name, detail: "\(error)"))
            stopLocked()
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection, generation gen: UInt64) {
        guard gen == generation, listener != nil else {
            connection.forceCancel()
            return
        }
        let id = ObjectIdentifier(connection)
        let peer = connection.endpoint.shortDescription
        guard pending.count < configuration.maxPendingHandshakes else {
            events(.rejected(peer: peer, reason: .tooManyPendingHandshakes, detail: "\(pending.count) already pending"))
            connection.forceCancel()
            return
        }
        pending[id] = connection
        let timeout = configuration.handshakeTimeout
        queue.asyncAfter(deadline: .now() + timeout) { [weak self, weak connection] in
            // Still pending (not authenticated, failed, or cancelled) after the deadline: drop it.
            guard let self, let connection, gen == self.generation, self.pending[id] === connection else { return }
            self.pending[id] = nil
            connection.stateUpdateHandler = nil
            connection.forceCancel()
            self.events(.rejected(peer: peer, reason: .handshakeTimeout, detail: "no completed handshake within \(timeout) s"))
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                // Only start auth/framing if this accept still belongs to the live listener.
                guard gen == self.generation, self.pending.removeValue(forKey: id) != nil else {
                    connection.stateUpdateHandler = nil
                    connection.forceCancel()
                    return
                }
                self.authenticated(connection, id: id, peer: peer)
            case .failed(let error), .waiting(let error):
                if self.pending.removeValue(forKey: id) != nil, gen == self.generation {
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

    /// Post-handshake enforcement: TLS 1.3, exact negotiated ALPN, and (defense in depth) the
    /// single-leaf P-256 pin check again.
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
        guard alpn == Self.alpn else {
            reject(connection, peer: peer, .alpnMismatch, "negotiated \(alpn)")
            return
        }
        let fp: SPKIFingerprint
        switch TLSProfile.verdict(forChain: facts.peerChain, pins: pins) {
        case .authorized(let f):
            fp = f
        case .unauthorized(let f):
            reject(connection, peer: peer, .pinMismatch, "post-handshake peer=\(f.short)")
            return
        case .noCertificate:
            reject(connection, peer: peer, .noClientCertificate, "post-handshake")
            return
        case .chainNotSingleLeaf(let n):
            reject(connection, peer: peer, .chainNotSingleLeaf, "post-handshake \(n) certificates")
            return
        case .notP256SPKI(let n):
            reject(connection, peer: peer, .notP256SPKI, "post-handshake SPKI \(n) bytes")
            return
        case .malformed(let why):
            reject(connection, peer: peer, .malformedCertificate, why)
            return
        }
        events(.accepted(AcceptedHandshake(peer: peer, alpn: alpn, tlsVersion: facts.tlsVersion, cipherSuite: facts.cipherSuite, peerFingerprint: fp)))
        let info = SessionPeer(transport: .wifi, endpoint: peer, fingerprint: fp, tlsVersion: facts.tlsVersion, cipherSuite: facts.cipherSuite)
        let session = StreamSession(
            connection: connection,
            peer: peer,
            info: info,
            hello: streamingHello,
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
        switch admission?(session) {
        case .busy(let activeHost)?:
            session.rejectBusy(activeHost: activeHost)
        case .refuse(let reason)?:
            session.refuse(reason)
        case .accept(let delegate)?:
            session.delegate = delegate
            session.start()
        case nil:
            session.start()
        }
    }

    private func reject(_ connection: NWConnection, peer: String, _ reason: RejectReason, _ detail: String) {
        events(.rejected(peer: peer, reason: reason, detail: detail))
        connection.stateUpdateHandler = nil
        connection.forceCancel()
    }
}
