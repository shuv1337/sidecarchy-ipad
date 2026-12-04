import CoreGraphics
import Foundation
import Network

/// Receiver display geometry advertised in `hello`.
struct DisplayGeometry: Equatable, Sendable {
    var pixelsWide: UInt32
    var pixelsHigh: UInt32
    var scale: Double

    init(pixelsWide: UInt32, pixelsHigh: UInt32, scale: Double) {
        self.pixelsWide = pixelsWide
        self.pixelsHigh = pixelsHigh
        self.scale = scale
    }

    /// From a view size in points and its display scale.
    init(points size: CGSize, scale: CGFloat) {
        pixelsWide = UInt32(max((size.width * scale).rounded(), 1))
        pixelsHigh = UInt32(max((size.height * scale).rounded(), 1))
        self.scale = Double(scale)
    }
}

/// Immutable view of the controller state for the UI.
struct SessionSnapshot: Equatable, Sendable {
    enum Phase: String, Sendable {
        case idle
        /// Connected and `hello` sent; waiting for `welcome`.
        case handshaking
        case streaming
    }

    var phase: Phase = .idle
    var transport: TransportKind?
    var endpoint: String?
    var peerFingerprint: String?
    var tlsVersion: String?
    var geometry: DisplayGeometry
    var videoWidth: Int32?
    var videoHeight: Int32?
    var decodeFPS: Double = 0
    var rttMilliseconds: Double?
    var droppedDecodedFrames: UInt64 = 0
    var decodeErrors: UInt64 = 0
    var wifiEnabled = false
    var usbEnabled = false

    var isActive: Bool { phase != .idle }
}

/// Drives the receiver: both listeners (Wi-Fi mTLS `:9443`, USB loopback `127.0.0.1:9000`), the
/// single active display session, the decoder, and the iPadOS lifecycle rules.
///
/// Multi-host policy: one active session at a time, keyed by the verified sender `spki_sha256`
/// (or "USB" for the loopback tunnel). A reconnect from the same key replaces the stale
/// session; any other sender completes its handshake, receives `busy`, and is closed without
/// disturbing the active host.
///
/// Threading: listeners, sessions, the decoder, and all state below run on `queue`. Public
/// methods may be called from any thread other than `queue`.
final class DisplaySessionController: @unchecked Sendable, StreamSessionDelegate {
    struct Configuration: Sendable {
        var wifiPort = NWEndpoint.Port(rawValue: Wire.streamingPort)!
        var usbPort = NWEndpoint.Port(rawValue: Wire.usbLoopbackPort)!
        /// Restrict the Wi-Fi listener to loopback (tests only).
        var wifiLoopbackOnly = false
        var resizeDebounce: TimeInterval = 0.3
        var statsInterval: TimeInterval = 1
        var watchdogTimeout: TimeInterval? = 5
        var maxFps: UInt32 = 60
    }

    private enum PeerKey: Equatable {
        case usb
        case spki(Data)

        init(_ info: SessionPeer) {
            if info.transport == .wifi, let fp = info.fingerprint {
                self = .spki(fp.bytes)
            } else {
                self = .usb
            }
        }
    }

    let configuration: Configuration
    let queue = DispatchQueue(label: "dev.shuv.sidecarchy.session", qos: .userInteractive)
    let decoder: VideoDecoder
    var mailbox: FrameMailbox<DecodedFrame> { decoder.mailbox }

    private let events: TransportEventHandler
    private let lock = NSLock()
    private var _onSnapshot: (@Sendable (SessionSnapshot) -> Void)?
    /// Called on `queue` after every state change.
    var onSnapshot: (@Sendable (SessionSnapshot) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onSnapshot }
        set { lock.lock(); _onSnapshot = newValue; lock.unlock() }
    }

    // Listener handles: touched only from public methods (never on `queue`), guarded by `lock`.
    private var wifi: MTLSListener?
    private var wifiConfig: MTLSListener.Configuration?
    private var usb: USBLoopbackListener?
    private var usbHello: HelloMessage?

    // Confined to `queue`.
    private var active: StreamSession?
    private var geometry: DisplayGeometry
    private var pendingGeometry: DisplayGeometry?
    private var resizeTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var lastStatsDecoded: UInt64 = 0
    private var lastStatsTime = DispatchTime.now()
    private var decodeFPS: Double = 0
    private var rtt: Double?
    private var wasBackgrounded = false
    private var backgroundFlush: (@Sendable () -> Void)?

    init(
        configuration: Configuration = Configuration(),
        geometry: DisplayGeometry,
        decoder: VideoDecoder = VideoDecoder(),
        events: @escaping TransportEventHandler
    ) {
        self.configuration = configuration
        self.geometry = geometry
        self.decoder = decoder
        self.events = events
        decoder.onNeedKeyframe = { [weak self] in
            guard let self else { return }
            self.queue.async { self.requestKeyframe() }
        }
    }

    // MARK: Listeners

    var wifiPort: UInt16? { withLock { wifi }?.port }
    var usbPort: UInt16? { withLock { usb }?.port }
    var isWiFiListening: Bool { withLock { wifi }?.isListening ?? false }
    var isUSBListening: Bool { withLock { usb }?.isListening ?? false }

    /// Starts (or restarts) the USB loopback listener. `receiverID` is advertised in `hello`.
    func startUSB(receiverID: String?) throws {
        var hello = HelloMessage(pixelsWide: 1, pixelsHigh: 1, scale: 1, id: receiverID)
        hello.maxFps = configuration.maxFps
        let listener = USBLoopbackListener(
            port: configuration.usbPort, hello: hello, queue: queue,
            admission: { [weak self] in self?.admit($0) ?? .busy(activeHost: "unavailable") },
            events: events
        )
        let old = withLock { () -> USBLoopbackListener? in
            defer { usb = listener; usbHello = hello }
            return usb
        }
        old?.stop()
        try listener.start()
        publishAsync()
    }

    func stopUSB() {
        let old = withLock { () -> USBLoopbackListener? in defer { usb = nil; usbHello = nil }; return usb }
        old?.stop()
        publishAsync()
    }

    /// Starts (or restarts) the Wi-Fi TLS 1.3 mTLS listener for the given identity and sender pins.
    func startWiFi(identity: DeviceIdentity, authorizedSenderPins: [SPKIFingerprint]) throws {
        var hello = HelloMessage(pixelsWide: 1, pixelsHigh: 1, scale: 1, id: identity.deviceID)
        hello.maxFps = configuration.maxFps
        let config = MTLSListener.Configuration(
            port: configuration.wifiPort,
            identity: identity,
            authorizedSenderPins: authorizedSenderPins,
            hello: hello,
            loopbackOnly: configuration.wifiLoopbackOnly
        )
        try startWiFi(config)
    }

    private func startWiFi(_ config: MTLSListener.Configuration) throws {
        let listener = MTLSListener(
            configuration: config, queue: queue,
            admission: { [weak self] in self?.admit($0) ?? .busy(activeHost: "unavailable") },
            events: events
        )
        let old = withLock { () -> MTLSListener? in
            defer { wifi = listener; wifiConfig = config }
            return wifi
        }
        old?.stop()
        try listener.start()
        publishAsync()
    }

    func stopWiFi() {
        let old = withLock { () -> MTLSListener? in defer { wifi = nil; wifiConfig = nil }; return wifi }
        old?.stop()
        publishAsync()
    }

    /// Recreates any configured listener that was cancelled or failed (e.g. after suspension).
    /// Returns the names of listeners that were restarted.
    @discardableResult
    func ensureListeners() -> [String] {
        var restarted: [String] = []
        let (wifiListener, wifiConfig, usbListener, usbHello) = withLock { (wifi, self.wifiConfig, usb, self.usbHello) }
        if let wifiConfig, !(wifiListener?.isListening ?? false) {
            if (try? startWiFi(wifiConfig)) != nil { restarted.append(MTLSListener.name) }
        }
        if let usbHello, !(usbListener?.isListening ?? false) {
            if (try? startUSB(receiverID: usbHello.id)) != nil { restarted.append(USBLoopbackListener.name) }
        }
        return restarted
    }

    func stopAll() {
        stopWiFi()
        stopUSB()
        queue.sync {
            active?.close("receiver stopped")
            active = nil
            stopStatsTimer()
            resizeTimer?.cancel()
            resizeTimer = nil
        }
        decoder.reset()
    }

    // MARK: Geometry

    var currentGeometry: DisplayGeometry { queue.sync { geometry } }

    /// Reports the window's pixel geometry. While a session is active, changes are debounced by
    /// `resizeDebounce` (300 ms) and then re-sent as `hello`; otherwise they apply immediately.
    func updateGeometry(_ next: DisplayGeometry) {
        queue.async { [self] in
            guard active != nil else {
                pendingGeometry = nil
                resizeTimer?.cancel()
                resizeTimer = nil
                if geometry != next {
                    geometry = next
                    publish()
                }
                return
            }
            pendingGeometry = next
            resizeTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + configuration.resizeDebounce)
            timer.setEventHandler { [weak self] in self?.applyPendingGeometry() }
            resizeTimer = timer
            timer.resume()
        }
    }

    private func applyPendingGeometry() {
        resizeTimer?.cancel()
        resizeTimer = nil
        guard let next = pendingGeometry else { return }
        pendingGeometry = nil
        guard next != geometry else { return }
        geometry = next
        active?.applyGeometry(pixelsWide: next.pixelsWide, pixelsHigh: next.pixelsHigh, scale: next.scale, maxFps: configuration.maxFps)
        publish()
    }

    // MARK: Outbound

    func send(_ event: InputEvent) {
        let payload = event.jsonData()
        queue.async { [self] in
            guard let active, active.welcomed else { return }
            active.send(payload)
        }
    }

    /// User-initiated disconnect: `closing`, then close.
    func disconnect() {
        queue.async { [self] in
            active?.sendThenClose(ControlMessage.simple("closing"), reason: "user disconnected")
        }
    }

    // MARK: Lifecycle

    /// `sceneWillResignActive`: intentionally does nothing. Control Center, Notification Center,
    /// and Stage Manager focus changes must not tear down the display.
    func sceneWillResignActive() {}

    /// `sceneDidEnterBackground`: tell the sender we are sleeping and close once flushed.
    /// `flushed` is called (on `queue`) when the session is closed or immediately if idle.
    func sceneDidEnterBackground(flushed: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            wasBackgrounded = true
            guard let active else {
                flushed()
                return
            }
            backgroundFlush = flushed
            active.sendThenClose(ControlMessage.simple("sleeping"), reason: "receiver sleeping (background)")
        }
    }

    /// `sceneDidBecomeActive`: recreate dead listeners and, if we were backgrounded, reset the
    /// decoder (its hardware session does not survive suspension).
    func sceneDidBecomeActive() {
        ensureListeners()
        queue.async { [self] in
            guard wasBackgrounded else { return }
            wasBackgrounded = false
            decoder.reset()
            if active != nil { requestKeyframe() }
            publish()
        }
    }

    // MARK: Admission (on `queue`)

    private func admit(_ session: StreamSession) -> SessionAdmission {
        dispatchPrecondition(condition: .onQueue(queue))
        if let current = active {
            guard PeerKey(current.info) == PeerKey(session.info) else {
                events(.controlFrame(peer: session.peer, type: "busy", summary: "active host \(Self.hostLabel(current.info))"))
                return .busy(activeHost: Self.hostLabel(current.info))
            }
            active = nil
            current.close("replaced by reconnect from the same host")
        }
        active = session
        session.watchdogTimeout = configuration.watchdogTimeout
        session.applyGeometry(pixelsWide: geometry.pixelsWide, pixelsHigh: geometry.pixelsHigh, scale: geometry.scale, maxFps: configuration.maxFps)
        decoder.reset()
        rtt = nil
        decodeFPS = 0
        startStatsTimer()
        publish()
        return .accept(self)
    }

    static func hostLabel(_ info: SessionPeer) -> String {
        switch info.transport {
        case .usb: return "USB-C"
        case .wifi: return info.fingerprint?.short ?? info.endpoint
        }
    }

    // MARK: StreamSessionDelegate (on `queue`)

    func session(_ session: StreamSession, didReceiveControl message: ControlMessage) {
        guard session === active else { return }
        if message.type == "welcome" { publish() }
    }

    func session(_ session: StreamSession, didReceiveVideo payload: Data) {
        guard session === active else { return }
        decoder.decode(payload)
    }

    func session(_ session: StreamSession, didMeasureRTT milliseconds: Double) {
        guard session === active else { return }
        rtt = milliseconds
    }

    func sessionDidClose(_ session: StreamSession, reason: String) {
        guard session === active else { return }
        active = nil
        stopStatsTimer()
        decoder.reset()
        rtt = nil
        decodeFPS = 0
        if let flush = backgroundFlush {
            backgroundFlush = nil
            flush()
        }
        publish()
    }

    // MARK: Stats & keyframes (on `queue`)

    private func requestKeyframe() {
        guard let active, !active.closed else { return }
        active.send(ControlMessage.simple("kf"))
    }

    private func startStatsTimer() {
        stopStatsTimer()
        lastStatsDecoded = decoder.stats.decoded
        lastStatsTime = .now()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + configuration.statsInterval, repeating: configuration.statsInterval)
        timer.setEventHandler { [weak self] in self?.statsTick() }
        statsTimer = timer
        timer.resume()
    }

    private func stopStatsTimer() {
        statsTimer?.cancel()
        statsTimer = nil
    }

    private func statsTick() {
        let decoded = decoder.stats.decoded
        let now = DispatchTime.now()
        let elapsed = Double(now.uptimeNanoseconds - lastStatsTime.uptimeNanoseconds) / 1e9
        let delta = decoded >= lastStatsDecoded ? decoded - lastStatsDecoded : decoded
        decodeFPS = elapsed > 0 ? Double(delta) / elapsed : 0
        lastStatsDecoded = decoded
        lastStatsTime = now
        if let active, active.welcomed {
            active.send(statsPayload())
        }
        publish()
    }

    /// Call on `queue`.
    func statsPayload() -> Data {
        let s = decoder.stats
        let m = mailbox.counters
        var fields = [
            #""type":"stats""#,
            #""fps":\#(JSONText.number((decodeFPS * 10).rounded() / 10))"#,
            #""decoded":\#(s.decoded)"#,
            #""displayDrops":\#(m.dropped)"#,
            #""decodeErrors":\#(s.decodeErrors)"#,
            #""kfRequests":\#(s.keyframeRequests)"#,
        ]
        if let rtt { fields.append(#""rtt":\#(JSONText.number((rtt * 10).rounded() / 10))"#) }
        return Data("{\(fields.joined(separator: ","))}".utf8)
    }

    // MARK: Snapshot

    /// Current snapshot (blocks on `queue`; do not call from `queue`).
    var snapshot: SessionSnapshot { queue.sync { makeSnapshot() } }

    private func publishAsync() {
        queue.async { [self] in publish() }
    }

    private func publish() {
        let snap = makeSnapshot()
        onSnapshot?(snap)
    }

    private func makeSnapshot() -> SessionSnapshot {
        var s = SessionSnapshot(geometry: geometry)
        if let active {
            s.phase = active.welcomed ? .streaming : .handshaking
            s.transport = active.info.transport
            s.endpoint = active.info.endpoint
            s.peerFingerprint = active.info.fingerprint?.short
            s.tlsVersion = active.info.tlsVersion
        }
        if let d = decoder.dimensions {
            s.videoWidth = d.width
            s.videoHeight = d.height
        }
        s.decodeFPS = decodeFPS
        s.rttMilliseconds = rtt
        s.droppedDecodedFrames = mailbox.counters.dropped
        s.decodeErrors = decoder.stats.decodeErrors
        // `isListening` would `sync` onto `queue`, so report whether each listener is configured.
        let (w, u) = withLock { (wifi != nil, usb != nil) }
        s.wifiEnabled = w
        s.usbEnabled = u
        return s
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
