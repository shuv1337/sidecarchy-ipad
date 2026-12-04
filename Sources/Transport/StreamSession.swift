import Foundation
import Network

/// Receiver-side pv-3 session over an already-established connection (TLS or USB loopback).
///
/// Sends `hello` immediately, reassembles Sender → Receiver frames, logs control traffic,
/// and pings every 2 s once `welcome` arrives. All state is confined to `queue`.
final class StreamSession: @unchecked Sendable {
    let peer: String
    private let connection: NWConnection
    private let hello: HelloMessage
    private let queue: DispatchQueue
    private let events: TransportEventHandler
    private let onClose: @Sendable () -> Void

    private var reader = FrameReader(maxLength: Framing.senderToReceiverMax)
    private var pingTimer: DispatchSourceTimer?
    private var videoCount = 0
    private var closed = false

    static let pingInterval: TimeInterval = 2

    init(
        connection: NWConnection,
        peer: String,
        hello: HelloMessage,
        queue: DispatchQueue,
        events: @escaping TransportEventHandler,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.connection = connection
        self.peer = peer
        self.hello = hello
        self.queue = queue
        self.events = events
        self.onClose = onClose
    }

    /// Call on `queue` once the connection is `.ready`.
    func start() {
        send(hello.jsonData())
        receive()
    }

    func close(_ detail: String) {
        guard !closed else { return }
        closed = true
        pingTimer?.cancel()
        pingTimer = nil
        connection.cancel()
        events(.closed(peer: peer, detail: detail))
        onClose()
    }

    private func send(_ payload: Data) {
        guard !closed else { return }
        do {
            let frame = try Framing.frame(payload, maxLength: Framing.receiverToSenderMax)
            connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                guard let self, let error else { return }
                self.queue.async { self.close("send failed: \(error)") }
            })
        } catch {
            close("framing: \(error)")
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                if let data, !data.isEmpty {
                    do {
                        for payload in try self.reader.push(data) {
                            self.handle(payload)
                        }
                    } catch {
                        self.close("framing violation: \(error)")
                        return
                    }
                }
                if let error {
                    self.close("receive error: \(error)")
                } else if isComplete {
                    self.close("peer closed")
                } else {
                    self.receive()
                }
            }
        }
    }

    private func handle(_ payload: Data) {
        switch Demux.classify(payload) {
        case .video:
            videoCount += 1
            if videoCount == 1 || videoCount % 120 == 0 {
                events(.videoFrame(peer: peer, bytes: payload.count, count: videoCount))
            }
        case .control:
            guard let msg = ControlMessage(payload: payload) else {
                events(.controlFrame(peer: peer, type: "?", summary: "unparseable JSON (\(payload.count) B)"))
                return
            }
            switch msg.type {
            case "welcome":
                let pv = msg.int("pv").map(String.init) ?? "?"
                let min = msg.int("min").map(String.init) ?? "?"
                var summary = "pv=\(pv) min=\(min)"
                if let codec = msg.string("codec") { summary += " codec=\(codec)" }
                if let sender = msg.string("senderId") { summary += " senderId=\(sender)" }
                events(.controlFrame(peer: peer, type: "welcome", summary: summary))
                startPinging()
            case "pong":
                if let t = msg.double("t") {
                    let rtt = Date().timeIntervalSince1970 * 1000 - t
                    events(.controlFrame(peer: peer, type: "pong", summary: String(format: "rtt=%.1f ms", rtt)))
                } else {
                    events(.controlFrame(peer: peer, type: "pong", summary: ""))
                }
            case "ping":
                let keys = msg.fields.keys.filter { $0 != "type" }.sorted()
                let summary = keys.map { "\($0)=\(msg.fields[$0] ?? "")" }.joined(separator: " ")
                events(.controlFrame(peer: peer, type: "ping", summary: summary))
            case "updateRequired":
                events(.controlFrame(peer: peer, type: "updateRequired", summary: msg.string("message") ?? ""))
            default:
                events(.controlFrame(peer: peer, type: msg.type, summary: "(\(payload.count) B)"))
            }
        }
    }

    private func startPinging() {
        guard pingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.pingInterval)
        timer.setEventHandler { [weak self] in
            self?.send(ControlMessage.ping(t: Date().timeIntervalSince1970 * 1000))
        }
        pingTimer = timer
        timer.resume()
    }
}

extension NWEndpoint {
    var shortDescription: String {
        switch self {
        case .hostPort(let host, let port): return "\(host):\(port)"
        default: return "\(self)"
        }
    }
}
