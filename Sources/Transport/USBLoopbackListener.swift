import Foundation
import Network

/// Plain-TCP pv-3 listener bound strictly to `127.0.0.1:<port>` on the loopback interface,
/// reachable only through a USB `usbmuxd` tunnel. Never advertised over Bonjour.
/// Fails closed (and stays down) if the port is already in use.
final class USBLoopbackListener: @unchecked Sendable {
    static let name = "USB loopback listener"

    let requestedPort: NWEndpoint.Port
    private let hello: HelloMessage
    private let events: TransportEventHandler
    private let queue = DispatchQueue(label: "dev.shuv.sidecarchy.usb-loopback")
    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: StreamSession] = [:]

    init(port: NWEndpoint.Port = NWEndpoint.Port(rawValue: Wire.usbLoopbackPort)!, hello: HelloMessage, events: @escaping TransportEventHandler) {
        requestedPort = port
        self.hello = hello
        self.events = events
    }

    /// Loopback-only parameters: required local endpoint `127.0.0.1:<port>`, loopback interface, no reuse.
    static func parameters(port: NWEndpoint.Port) -> NWParameters {
        let params = NWParameters.tcp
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

    func start() throws {
        let listener = try NWListener(using: Self.parameters(port: requestedPort))
        // No `listener.service`: never advertised via Bonjour.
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
            let active = Array(sessions.values)
            sessions.removeAll()
            for s in active { s.close("listener stopped") }
        }
    }

    private func handleListenerState(_ state: NWListener.State) {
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
            listener?.cancel()
            listener = nil
            events(.listenerFailed(name: Self.name, detail: detail))
        case .cancelled:
            events(.listenerStopped(name: Self.name))
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let peer = connection.endpoint.shortDescription
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                self.events(.loopbackConnection(peer: peer))
                let session = StreamSession(
                    connection: connection, peer: peer, hello: self.hello, queue: self.queue, events: self.events,
                    onClose: { [weak self] in self?.sessions[id] = nil }
                )
                self.sessions[id] = session
                session.start()
            case .failed(let error):
                self.sessions[id]?.close("\(error)")
                connection.cancel()
            case .cancelled:
                self.sessions[id]?.close("cancelled")
            default:
                break
            }
        }
        connection.start(queue: queue)
    }
}
