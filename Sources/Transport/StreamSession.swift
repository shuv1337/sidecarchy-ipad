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
    /// Close immediately without sending anything (not even `hello`), e.g. while the receiver
    /// app is in the background.
    case refuse(reason: String)
}

typealias SessionAdmissionHandler = (StreamSession) -> SessionAdmission

/// Receiver-side pv-3 session over an already-established connection (TLS or USB loopback).
///
/// Sends `hello` on start, reassembles Sender → Receiver frames, forwards them to its delegate,
/// pings every 2 s once a valid `welcome` arrives, and (optionally) closes when the sender goes
/// silent. All state is confined to `queue`.
///
/// Pre-stream deadline: if no valid `welcome` arrives within `welcomeTimeout` after `hello`, the
/// session closes so a silent peer cannot hold the single active display slot. Video and input
/// are gated on a validated `welcome`.
///
/// Outbound backpressure: Receiver → Sender bytes that the connection has not yet processed are
/// tracked. At or above the cap, input motion (`touch` moved, `pencil` move/hover, `scroll`) is
/// coalesced so at most one latest update per motion kind waits between contact transitions;
/// contact transitions (`began`/`ended`/`cancelled`, pencil `down`/`up`, `proximity`) are always
/// queued in order. A frame is sent only if it keeps unprocessed bytes within the cap (a lone
/// frame always goes on an idle connection). Control messages also wait for capacity and stay
/// in call order with queued input. A final
/// `sleeping`/`closing` first flushes queued contact transitions (dropping stale motion).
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
    /// Close if no valid `welcome` arrives this long after `hello`. Nil disables. Set before `start()`.
    var welcomeTimeout: TimeInterval? = StreamSession.defaultWelcomeTimeout
    /// Force-close if a final `sleeping`/`closing`/`busy` frame is not processed within this long.
    var closeFlushDeadline: TimeInterval = StreamSession.defaultCloseFlushDeadline
    /// Outbound backpressure thresholds (unprocessed bytes, unprocessed input messages).
    var maxOutstandingBytes = StreamSession.defaultMaxOutstandingBytes
    var maxOutstandingInputMessages = StreamSession.defaultMaxOutstandingInputMessages

    private var reader = FrameReader(maxLength: Framing.senderToReceiverMax)
    private var pingTimer: DispatchSourceTimer?
    private var welcomeTimer: DispatchSourceTimer?
    private var flushTimer: DispatchSourceTimer?
    private var lastReceive = DispatchTime.now()
    private var videoCount = 0
    private var started = false
    private(set) var welcomed = false
    /// Set as soon as a final frame is queued: no new frames can be enqueued afterwards.
    private(set) var closing = false
    private(set) var closed = false

    // Outbound accounting.
    private(set) var outstandingBytes = 0
    private(set) var outstandingInputMessages = 0
    private var pendingInput: [PendingInput] = []
    /// Motion updates merged into an already-queued update while backpressured.
    private(set) var coalescedInputCount: UInt64 = 0
    /// Video payloads ignored because they arrived before a valid `welcome`.
    private(set) var preWelcomeVideoDropped = 0

    #if DEBUG
    /// Test seam: when true, `.contentProcessed` completions are held (simulating a peer that
    /// stopped draining the connection) until `releaseHeldSendCompletions()`.
    var holdSendCompletions = false
    private var heldCompletions: [() -> Void] = []
    var heldSendCompletionCount: Int { heldCompletions.count }

    func releaseNextHeldSendCompletion() {
        if !heldCompletions.isEmpty { heldCompletions.removeFirst()() }
    }

    func releaseHeldSendCompletions() {
        holdSendCompletions = false
        let held = heldCompletions
        heldCompletions.removeAll()
        held.forEach { $0() }
    }
    #endif

    static let pingInterval: TimeInterval = 2
    static let defaultWelcomeTimeout: TimeInterval = 5
    static let defaultCloseFlushDeadline: TimeInterval = 2.5
    static let defaultMaxOutstandingBytes = 64 * 1024
    static let defaultMaxOutstandingInputMessages = 64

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
        startWelcomeTimer()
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
        guard started, !closed, !closing else { return false }
        send(hello.jsonData())
        return true
    }

    /// Sends or queues one Receiver → Sender control payload in order.
    func send(_ payload: Data) {
        guard !closing, !closed else { return }
        if pendingInput.isEmpty, canTransmitBytes(payloadBytes: payload.count) {
            transmit(payload, isInput: false, then: nil)
        } else {
            pendingInput.append(PendingInput(item: .control(payload), motion: nil))
        }
    }

    /// Sends one input event, subject to the `welcome` gate and outbound backpressure.
    func sendInput(_ event: InputEvent) {
        guard welcomed, !closing, !closed else { return }
        let payload = event.jsonData()
        if pendingInput.isEmpty, canTransmitInput(payloadBytes: payload.count) {
            transmit(payload, isInput: true, then: nil)
        } else {
            enqueue(event)
        }
    }

    /// Input events waiting for the connection to drain.
    var pendingInputCount: Int { pendingInput.count }

    var isBackpressured: Bool {
        outstandingBytes >= maxOutstandingBytes || outstandingInputMessages >= maxOutstandingInputMessages
    }

    /// A lone oversized frame can go on an idle connection so it never deadlocks the queue.
    func canTransmitBytes(payloadBytes: Int) -> Bool {
        outstandingBytes == 0 || outstandingBytes + Framing.headerLength + payloadBytes <= maxOutstandingBytes
    }

    func canTransmitInput(payloadBytes: Int) -> Bool {
        outstandingInputMessages < maxOutstandingInputMessages && canTransmitBytes(payloadBytes: payloadBytes)
    }

    /// Sends a final payload (e.g. `busy`, `closing`, `sleeping`), then closes once it is flushed.
    /// From this call on nothing else is sent. If the flush stalls for `closeFlushDeadline`, the
    /// connection is force-cancelled so `sessionDidClose` (and any flush callback) always fires.
    func sendThenClose(_ payload: Data, reason: String) {
        guard !closed, !closing else { return }
        closing = true
        cancelWelcomeTimer()
        pingTimer?.cancel()
        pingTimer = nil
        // Queued contact transitions (releases above all) and control still go out, in order,
        // ahead of the final frame so the host never sees a stuck press; stale motion is dropped.
        pendingInput.removeAll { $0.motion != nil }
        pendingInput.append(PendingInput(item: .control(payload), motion: nil, closeReason: reason))
        let deadline = closeFlushDeadline
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + deadline)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            self.close("\(reason); final frame not flushed within \(deadline) s", force: true)
        }
        flushTimer = timer
        timer.resume()
        drainPendingInput()
    }

    /// Answers a second sender: `busy` then close, without ever sending `hello`.
    func rejectBusy(activeHost: String) {
        started = true
        let payload = Data(#"{"type":"busy","activeHost":\#(JSONText.string(activeHost))}"#.utf8)
        sendThenClose(payload, reason: "busy (active host \(activeHost))")
    }

    /// Closes without sending anything (admission refused, e.g. receiver backgrounded).
    func refuse(_ reason: String) {
        started = true
        close("refused: \(reason)", force: true)
    }

    func close(_ detail: String, force: Bool = false) {
        guard !closed else { return }
        closed = true
        pingTimer?.cancel()
        pingTimer = nil
        cancelWelcomeTimer()
        flushTimer?.cancel()
        flushTimer = nil
        pendingInput.removeAll()
        if force {
            connection.forceCancel()
        } else {
            connection.cancel()
        }
        events(.closed(peer: peer, detail: detail))
        onClose()
        delegate?.sessionDidClose(self, reason: detail)
    }

    // MARK: Outbound

    private func transmit(_ payload: Data, isInput: Bool, then completion: (@Sendable () -> Void)?) {
        guard !closed else { return }
        let frame: Data
        do {
            frame = try Framing.frame(payload, maxLength: Framing.receiverToSenderMax)
        } catch {
            close("framing: \(error)")
            return
        }
        let size = frame.count
        outstandingBytes += size
        if isInput { outstandingInputMessages += 1 }
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queue.async { [self] in
                let finish: () -> Void = { [weak self] in
                    self?.sendCompleted(size: size, isInput: isInput, error: error, then: completion)
                }
                #if DEBUG
                if self.holdSendCompletions {
                    self.heldCompletions.append(finish)
                    return
                }
                #endif
                finish()
            }
        })
    }

    private func sendCompleted(size: Int, isInput: Bool, error: NWError?, then completion: (@Sendable () -> Void)?) {
        outstandingBytes -= size
        if isInput { outstandingInputMessages -= 1 }
        guard !closed else { return }
        if let error {
            close("send failed: \(error)")
            return
        }
        completion?()
        drainPendingInput()
    }

    private enum MotionKind: Equatable {
        case touch, pencilMove, pencilHover, scroll
    }

    private enum PendingItem {
        case input(InputEvent)
        case control(Data)

        var payload: Data {
            switch self {
            case .input(let event): return event.jsonData()
            case .control(let data): return data
            }
        }

        var isInput: Bool { if case .input = self { true } else { false } }
    }

    private struct PendingInput {
        var item: PendingItem
        var motion: MotionKind?
        var closeReason: String? = nil
    }

    private static func motionKind(_ event: InputEvent) -> MotionKind? {
        switch event {
        case .touch(phase: .moved, _, _, _): return .touch
        case .pencil(let s) where s.phase == .move: return .pencilMove
        case .pencil(let s) where s.phase == .hover: return .pencilHover
        case .scroll: return .scroll
        default: return nil
        }
    }

    /// Queues `event`, merging a motion update into the newest queued update of the same kind
    /// since the last contact transition (scroll deltas accumulate; positions keep the latest).
    private func enqueue(_ event: InputEvent) {
        if let kind = Self.motionKind(event) {
            var i = pendingInput.count - 1
            while i >= 0, let queuedKind = pendingInput[i].motion {
                if queuedKind == kind {
                    if case .input(.scroll(let dx0, let dy0)) = pendingInput[i].item, case .scroll(let dx1, let dy1) = event {
                        pendingInput[i].item = .input(.scroll(dx: dx0 + dx1, dy: dy0 + dy1))
                    } else {
                        pendingInput[i].item = .input(event)
                    }
                    coalescedInputCount += 1
                    return
                }
                i -= 1
            }
            pendingInput.append(PendingInput(item: .input(event), motion: kind))
        } else {
            pendingInput.append(PendingInput(item: .input(event), motion: nil))
        }
    }

    private func drainPendingInput() {
        while let head = pendingInput.first, !closed {
            let payload = head.item.payload
            let fits = head.item.isInput
                ? canTransmitInput(payloadBytes: payload.count)
                : canTransmitBytes(payloadBytes: payload.count)
            guard fits else { return }
            pendingInput.removeFirst()
            if let reason = head.closeReason {
                transmit(payload, isInput: false) { [weak self] in self?.close(reason) }
            } else {
                transmit(payload, isInput: head.item.isInput, then: nil)
            }
        }
    }

    // MARK: Inbound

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

    /// Why a `welcome` is unacceptable, or nil if it is compatible (WIRE-PROTOCOL.md §4.2):
    /// `pv` and `min` are both required integers with `min <= 3 <= pv`, and `codec`, when
    /// present, must be one we advertised.
    static func welcomeProblem(_ msg: ControlMessage, supportedCodecs: [String] = ["h264"]) -> String? {
        guard let pv = msg.strictUInt32("pv") else { return "pv missing or not an integer" }
        guard let min = msg.strictUInt32("min") else { return "min missing or not an integer" }
        guard min <= pv else { return "min \(min) > pv \(pv)" }
        guard min <= Wire.protocolVersion, Wire.protocolVersion <= pv else {
            return "sender supports pv \(min)...\(pv), receiver speaks pv \(Wire.protocolVersion)"
        }
        if let codec = msg.fields["codec"] {
            guard let name = codec as? String, supportedCodecs.contains(name) else { return "unsupported codec" }
        }
        return nil
    }

    private func handle(_ payload: Data) {
        guard !closing else { return }
        switch Demux.classify(payload) {
        case .video:
            guard welcomed else {
                preWelcomeVideoDropped += 1
                if preWelcomeVideoDropped == 1 {
                    events(.controlFrame(peer: peer, type: "video", summary: "dropped before welcome (\(payload.count) B)"))
                }
                return
            }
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
                if msg.string("codec") == "h264" { summary += " codec=h264" }
                guard !welcomed else {
                    events(.controlFrame(peer: peer, type: "welcome", summary: "duplicate ignored (\(summary))"))
                    return
                }
                if let problem = Self.welcomeProblem(msg, supportedCodecs: hello.codecs ?? ["h264"]) {
                    events(.controlFrame(peer: peer, type: "welcome", summary: "rejected: \(problem) (\(summary))"))
                    close("incompatible welcome: \(problem)")
                    return
                }
                events(.controlFrame(peer: peer, type: "welcome", summary: summary))
                welcomed = true
                cancelWelcomeTimer()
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
                events(.controlFrame(peer: peer, type: "ping", summary: ""))
            case "updateRequired":
                events(.controlFrame(peer: peer, type: "updateRequired", summary: ""))
            default:
                events(.controlFrame(peer: peer, type: "unknown", summary: "(\(payload.count) B)"))
            }
            delegate?.session(self, didReceiveControl: msg)
        }
    }

    // MARK: Timers

    private func startWelcomeTimer() {
        guard let timeout = welcomeTimeout, !welcomed else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { [weak self] in
            guard let self, !self.welcomed, !self.closing, !self.closed else { return }
            self.close("no valid welcome within \(timeout) s")
        }
        welcomeTimer = timer
        timer.resume()
    }

    private func cancelWelcomeTimer() {
        welcomeTimer?.cancel()
        welcomeTimer = nil
    }

    private func startPinging() {
        guard pingTimer == nil else { return }
        lastReceive = .now()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.pingInterval)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed, !self.closing else { return }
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
