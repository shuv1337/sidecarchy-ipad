import Foundation
import Network

/// Plain-TCP pv-3 listener bound strictly to `127.0.0.1:<port>` on the loopback interface,
/// reachable only through a USB `usbmuxd` tunnel. Never advertised over Bonjour.
/// Fails closed (and stays down) if the port is already in use.
final class USBLoopbackListener: @unchecked Sendable {
    static let name = "USB loopback listener"

    let requestedPort: NWEndpoint.Port
    /// The exact `hello` sent on every session (`pv` always stamped to `3`).
    let streamingHello: HelloMessage
    private let events: TransportEventHandler
    private let queue: DispatchQueue
    private let admission: SessionAdmissionHandler?

    // State below is confined to `queue`.
    /// Bumped on every `start()`/`stop()`; callbacks from an older generation are discarded.
    private var generation: UInt64 = 0
    private var listener: NWListener?
    /// Accepted connections that have not reached `.ready` yet.
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var sessions: [ObjectIdentifier: StreamSession] = [:]

    /// - Parameter queue: serial queue for the listener and its sessions. Must not be the caller's
    ///   queue when calling `start()`/`stop()`/`port` (they `sync` onto it).
    init(
        port: NWEndpoint.Port = NWEndpoint.Port(rawValue: Wire.usbLoopbackPort)!,
        hello: HelloMessage,
        queue: DispatchQueue? = nil,
        admission: SessionAdmissionHandler? = nil,
        events: @escaping TransportEventHandler
    ) {
        requestedPort = port
        self.queue = queue ?? DispatchQueue(label: "dev.shuv.sidecarchy.usb-loopback")
        self.admission = admission
        var stamped = hello
        stamped.pv = UInt32(Wire.protocolVersion)
        streamingHello = stamped
        self.events = events
    }

    /// Loopback-only low-latency parameters: `TCP_NODELAY`, required local endpoint `127.0.0.1:<port>`,
    /// loopback interface, no reuse.
    static func parameters(port: NWEndpoint.Port) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = false
        params.includePeerToPeer = false
        return params
    }

    var port: UInt16? {
        queue.sync { listener?.port?.rawValue }
    }

    var isListening: Bool {
        queue.sync { listener != nil }
    }

    var trackedConnectionCount: Int {
        queue.sync { pending.count + sessions.count }
    }

    func start() throws {
        try queue.sync {
            stopLocked()
            generation &+= 1
            let gen = generation
            let listener = try NWListener(using: Self.parameters(port: requestedPort))
            // No `listener.service`: never advertised via Bonjour.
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

    /// Stops listening and immediately cancels every pending and active connection.
    func stop() {
        queue.sync { stopLocked() }
    }

    private func stopLocked() {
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
        for s in active { s.close("listener stopped") }
    }

    private func handleListenerState(_ state: NWListener.State, generation gen: UInt64) {
        if case .cancelled = state {
            events(.listenerStopped(name: Self.name))
            return
        }
        guard gen == generation else { return }
        switch state {
        case .ready:
            events(.listenerReady(name: Self.name, port: listener?.port?.rawValue ?? requestedPort.rawValue))
        case .failed(let error), .waiting(let error):
            let detail: String
            if case .posix(let code) = error, code == .EADDRINUSE {
                detail = "127.0.0.1:\(requestedPort.rawValue) already in use"
            } else {
                detail = "\(error)"
            }
            stopLocked()
            events(.listenerFailed(name: Self.name, detail: detail))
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
        pending[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                guard gen == self.generation, self.pending.removeValue(forKey: id) != nil else {
                    connection.stateUpdateHandler = nil
                    connection.forceCancel()
                    return
                }
                self.events(.loopbackConnection(peer: peer))
                let session = StreamSession(
                    connection: connection, peer: peer, info: .usb(endpoint: peer), hello: self.streamingHello,
                    queue: self.queue, events: self.events,
                    onClose: { [weak self] in self?.sessions[id] = nil }
                )
                self.sessions[id] = session
                switch self.admission?(session) {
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
            case .failed(let error), .waiting(let error):
                self.pending[id] = nil
                self.sessions[id]?.close("\(error)")
                connection.cancel()
            case .cancelled:
                self.pending[id] = nil
                self.sessions[id]?.close("cancelled")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }
}
