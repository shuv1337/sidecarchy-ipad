import Foundation
import Network

enum TransportKind: String, Sendable {
    /// TLS 1.3 mTLS over Wi-Fi/LAN (`:9443`).
    case wifi
    /// Plain TCP on `127.0.0.1:9000` through a `usbmuxd` tunnel.
    case usb
}

/// What a listener knows about an accepted peer.
struct SessionPeer: Sendable {
    let transport: TransportKind
    let endpoint: String
    /// Verified leaf `spki_sha256` (Wi-Fi only).
    let fingerprint: SPKIFingerprint?
    let tlsVersion: String?
    let cipherSuite: String?

    static func usb(endpoint: String) -> SessionPeer {
        SessionPeer(transport: .usb, endpoint: endpoint, fingerprint: nil, tlsVersion: nil, cipherSuite: nil)
    }
}

/// Receives a session's traffic. Every callback runs on the session's queue.
protocol StreamSessionDelegate: AnyObject {
    func session(_ session: StreamSession, didReceiveControl message: ControlMessage)
    func session(_ session: StreamSession, didReceiveVideo payload: Data)
    func session(_ session: StreamSession, didMeasureRTT milliseconds: Double)
    func sessionDidClose(_ session: StreamSession, reason: String)
}

/// Decides, on the listener queue and before anything is sent, whether an authenticated
/// connection becomes the active display session.
enum SessionAdmission {
    case accept(StreamSessionDelegate)
    /// Send `{"type":"busy","activeHost":...}` and close.
    case busy(activeHost: String)
}

typealias SessionAdmissionHandler = (StreamSession) -> SessionAdmission

/// Receiver-side pv-3 session over an already-established connection (TLS or USB loopback).
///
/// Sends `hello` on start, reassembles Sender → Receiver frames, forwards them to its delegate,
/// pings every 2 s once `welcome` arrives, and (optionally) closes when the sender goes silent.
/// All state is confined to `queue`.
final class StreamSession: @unchecked Sendable {
    let peer: String
    let info: SessionPeer
    private let connection: NWConnection
    private(set) var hello: HelloMessage
    private let queue: DispatchQueue
    private let events: TransportEventHandler
    private let onClose: @Sendable () -> Void
    weak var delegate: StreamSessionDelegate?

    /// Close if nothing arrives for this long after `welcome` (sender pings every 2 s). Nil disables.
    var watchdogTimeout: TimeInterval?

    private var reader = FrameReader(maxLength: Framing.senderToReceiverMax)
    private var pingTimer: DispatchSourceTimer?
    private var lastReceive = DispatchTime.now()
    private var videoCount = 0
    private var started = false
    private(set) var welcomed = false
    private(set) var closed = false

    static let pingInterval: TimeInterval = 2

    init(
        connection: NWConnection,
        peer: String,
        info: SessionPeer? = nil,
        hello: HelloMessage,
        queue: DispatchQueue,
        events: @escaping TransportEventHandler,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.connection = connection
        self.peer = peer
        self.info = info ?? .usb(endpoint: peer)
        self.hello = hello
        self.queue = queue
        self.events = events
        self.onClose = onClose
    }

    /// Call on `queue` once the connection is `.ready`.
    func start() {
        guard !started, !closed else { return }
        started = true
        send(hello.jsonData())
        receive()
    }

    /// Updates display geometry fields only (never `id`, `pv`, or anything else) and re-sends
    /// `hello` if the session has started. Returns true if a `hello` was sent.
    @discardableResult
    func applyGeometry(pixelsWide: UInt32, pixelsHigh: UInt32, scale: Double, maxFps: UInt32?) -> Bool {
        var next = hello
        next.pixelsWide = pixelsWide
        next.pixelsHigh = pixelsHigh
        next.scale = scale
        next.maxFps = maxFps
        guard next != hello else { return false }
        hello = next
        guard started, !closed else { return false }
        send(hello.jsonData())
        return true
    }

    /// Sends one Receiver → Sender JSON payload.
    func send(_ payload: Data) {
        send(payload, then: nil)
    }

    /// Sends a final payload (e.g. `busy`, `closing`, `sleeping`), then closes once it is flushed.
    func sendThenClose(_ payload: Data, reason: String) {
        guard !closed else { return }
        send(payload) { [weak self] in
            self?.close(reason)
        }
    }

    /// Answers a second sender: `busy` then close, without ever sending `hello`.
    func rejectBusy(activeHost: String) {
        started = true
        let payload = Data(#"{"type":"busy","activeHost":\#(JSONText.string(activeHost))}"#.utf8)
        sendThenClose(payload, reason: "busy (active host \(activeHost))")
    }

    func close(_ detail: String) {
        guard !closed else { return }
        closed = true
        pingTimer?.cancel()
        pingTimer = nil
        connection.cancel()
        events(.closed(peer: peer, detail: detail))
        onClose()
        delegate?.sessionDidClose(self, reason: detail)
    }

    private func send(_ payload: Data, then completion: (@Sendable () -> Void)?) {
        guard !closed else { return }
        do {
            let frame = try Framing.frame(payload, maxLength: Framing.receiverToSenderMax)
            connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    if let error {
                        self.close("send failed: \(error)")
                    } else {
                        completion?()
                    }
                }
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
                    self.lastReceive = .now()
                    do {
                        for payload in try self.reader.push(data) {
                            self.handle(payload)
                            if self.closed { return }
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
            delegate?.session(self, didReceiveVideo: payload)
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
                welcomed = true
                startPinging()
            case "pong":
                if let t = msg.double("t") {
                    let rtt = Date().timeIntervalSince1970 * 1000 - t
                    events(.controlFrame(peer: peer, type: "pong", summary: String(format: "rtt=%.1f ms", rtt)))
                    if rtt.isFinite, rtt >= 0 { delegate?.session(self, didMeasureRTT: rtt) }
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
            delegate?.session(self, didReceiveControl: msg)
        }
    }

    private func startPinging() {
        guard pingTimer == nil else { return }
        lastReceive = .now()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.pingInterval)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            if let timeout = self.watchdogTimeout,
               DispatchTime.now().uptimeNanoseconds - self.lastReceive.uptimeNanoseconds > UInt64(timeout * 1_000_000_000) {
                self.close("watchdog: no data from sender for \(Int(timeout)) s")
                return
            }
            self.send(ControlMessage.ping(t: Date().timeIntervalSince1970 * 1000))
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
