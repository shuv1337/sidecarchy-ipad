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
/// Multi-host policy: one active session at a time. Only a reconnect whose verified Wi-Fi sender
/// `spki_sha256` matches the active Wi-Fi session's pin replaces it (stale-connection recovery).
/// Every other sender — another paired host, or any USB connection while a session is active
/// (USB peers are unauthenticated, so two of them can never be proven to be the same host) —
/// completes its handshake, receives `busy`, and is closed without disturbing the active host.
///
/// Background policy: from `sceneDidEnterBackground` until the scene returns to the foreground,
/// new connections are refused without `hello` (listeners stay configured and bound), so a
/// sender's redial loop cannot wake the display while the app is suspended.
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
        /// Close a session that has not sent a valid `welcome` this long after `hello`.
        var welcomeTimeout: TimeInterval? = StreamSession.defaultWelcomeTimeout
        /// Force-close a session whose final `sleeping`/`closing` frame has not flushed in time.
        var closeFlushDeadline: TimeInterval = StreamSession.defaultCloseFlushDeadline
        var maxOutstandingBytes = StreamSession.defaultMaxOutstandingBytes
        var maxOutstandingInputMessages = StreamSession.defaultMaxOutstandingInputMessages
        var maxFps: UInt32 = 60
    }

    /// Whether `incoming` may replace `current`: only a same-pin verified Wi-Fi reconnect.
    static func canReplace(_ current: SessionPeer, with incoming: SessionPeer) -> Bool {
        guard current.transport == .wifi, incoming.transport == .wifi,
              let a = current.fingerprint, let b = incoming.fingerprint
        else { return false }
        return a == b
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
    /// True from `sceneDidEnterBackground` until the scene returns to the foreground.
    private var isBackgrounded = false
    /// The hardware decoder does not survive suspension; reset it on the next foreground.
    private var needsDecoderReset = false
    /// Flush callbacks bound to the specific session whose `sleeping` frame they wait for.
    private var backgroundFlushes: [(session: StreamSession, flush: @Sendable () -> Void)] = []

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
        // The configuration is recorded first (so `ensureListeners` can retry), but the handle
        // only once `start()` succeeds, so `usbEnabled` never reports a listener that failed.
        let old = withLock { () -> USBLoopbackListener? in
            defer { usb = nil; usbHello = hello }
            return usb
        }
        old?.stop()
        do {
            try startListener { try listener.start() }
        } catch {
            publishAsync()
            throw error
        }
        withLock { usb = listener }
        publishAsync()
    }

    #if DEBUG
    private var _failNextListenerStart: Error?
    /// Test seam: the next listener `start()` throws this error instead of starting.
    var failNextListenerStart: Error? {
        get { withLock { _failNextListenerStart } }
        set { withLock { _failNextListenerStart = newValue } }
    }
    #endif

    private func startListener(_ start: () throws -> Void) throws {
        #if DEBUG
        let injected = withLock { () -> Error? in
            defer { _failNextListenerStart = nil }
            return _failNextListenerStart
        }
        if let injected { throw injected }
        #endif
        try start()
    }

    func stopUSB() {
        let old = withLock { () -> USBLoopbackListener? in defer { usb = nil; usbHello = nil }; return usb }
        old?.stop()
        publishAsync()
    }

    /// Starts (or restarts) the Wi-Fi TLS 1.3 mTLS listener for the given identity and sender pins.
    func startWiFi(identity: DeviceIdentity, authorizedSenderPins: [SPKIFingerprint], name: String = "Sidecarchy") throws {
        var hello = HelloMessage(pixelsWide: 1, pixelsHigh: 1, scale: 1, id: identity.deviceID)
        hello.maxFps = configuration.maxFps
        let config = MTLSListener.Configuration(
            port: configuration.wifiPort,
            identity: identity,
            authorizedSenderPins: authorizedSenderPins,
            hello: hello,
            advertisedName: name,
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
            defer { wifi = nil; wifiConfig = config }
            return wifi
        }
        old?.stop()
        do {
            try startListener { try listener.start() }
        } catch {
            publishAsync()
            throw error
        }
        withLock { wifi = listener }
        publishAsync()
    }

    func updateWiFiPins(_ pins: [SPKIFingerprint], revoking revoked: SPKIFingerprint? = nil) {
        let listener = withLock {
            wifiConfig?.authorizedSenderPins = pins
            return wifi
        }
        listener?.updatePins(pins, revoking: revoked)
    }

    func updateWiFiName(_ name: String) {
        let listener = withLock {
            wifiConfig?.advertisedName = name
            return wifi
        }
        listener?.updateAdvertisedName(name)
    }

    func stopWiFi() {
        let old = withLock { () -> MTLSListener? in defer { wifi = nil; wifiConfig = nil }; return wifi }
        old?.stop(closing: { [self] in
            guard active?.info.transport == .wifi else { return nil }
            return active
        })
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

    /// Sends input on the active session once it has a valid `welcome` (subject to its
    /// outbound backpressure coalescing).
    func send(_ event: InputEvent) {
        queue.async { [self] in
            active?.sendInput(event)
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

    /// `sceneDidEnterBackground`: stop admitting sessions, tell the sender we are sleeping, and
    /// close once flushed. `flushed` is called (on `queue`) when that specific session has
    /// closed — at most `closeFlushDeadline` later, since a stalled flush is force-closed — or
    /// immediately if idle.
    func sceneDidEnterBackground(flushed: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            isBackgrounded = true
            needsDecoderReset = true
            guard let active else {
                flushed()
                return
            }
            backgroundFlushes.append((active, flushed))
            active.sendThenClose(ControlMessage.simple("sleeping"), reason: "receiver sleeping (background)")
        }
    }

    /// `sceneWillEnterForeground`: admit sessions again and recreate dead listeners.
    func sceneWillEnterForeground() {
        ensureListeners()
        queue.async { [self] in returnToForeground() }
    }

    /// `sceneDidBecomeActive`: recreate dead listeners and, if we were backgrounded, reset the
    /// decoder (its hardware session does not survive suspension).
    func sceneDidBecomeActive() {
        ensureListeners()
        queue.async { [self] in returnToForeground() }
    }

    /// Whether new sessions are currently admitted (false while backgrounded).
    var isAdmittingSessions: Bool { queue.sync { !isBackgrounded } }

    private func returnToForeground() {
        isBackgrounded = false
        guard needsDecoderReset else { return }
        needsDecoderReset = false
        decoder.reset()
        if active != nil { requestKeyframe() }
        publish()
    }

    /// Runs `body` on `queue` with the active session (tests and diagnostics).
    func withActiveSession<T>(_ body: (StreamSession?) -> T) -> T {
        queue.sync { body(active) }
    }

    // MARK: Admission (on `queue`)

    private func admit(_ session: StreamSession) -> SessionAdmission {
        dispatchPrecondition(condition: .onQueue(queue))
        if isBackgrounded {
            events(.controlFrame(peer: session.peer, type: "refused", summary: "receiver is in the background"))
            return .refuse(reason: "receiver is in the background")
        }
        if let current = active {
            guard Self.canReplace(current.info, with: session.info) else {
                events(.controlFrame(peer: session.peer, type: "busy", summary: "active host \(Self.hostLabel(current.info))"))
                return .busy(activeHost: Self.hostLabel(current.info))
            }
            active = nil
            current.close("replaced by reconnect from the same host")
        }
        active = session
        session.watchdogTimeout = configuration.watchdogTimeout
        session.welcomeTimeout = configuration.welcomeTimeout
        session.closeFlushDeadline = configuration.closeFlushDeadline
        session.maxOutstandingBytes = configuration.maxOutstandingBytes
        session.maxOutstandingInputMessages = configuration.maxOutstandingInputMessages
        session.applyGeometry(pixelsWide: geometry.pixelsWide, pixelsHigh: geometry.pixelsHigh, scale: geometry.scale, maxFps: configuration.maxFps)
        // The session queue owns the shared mailbox: `reset()` clears it for the new session.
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
        // The session already drops pre-`welcome` video; this is defense in depth.
        guard session === active, session.welcomed else { return }
        decoder.decode(payload)
    }

    func session(_ session: StreamSession, didMeasureRTT milliseconds: Double) {
        guard session === active else { return }
        rtt = milliseconds
    }

    func sessionDidClose(_ session: StreamSession, reason: String) {
        let flushes = backgroundFlushes.filter { $0.session === session }.map(\.flush)
        backgroundFlushes.removeAll { $0.session === session }
        if session === active {
            active = nil
            stopStatsTimer()
            decoder.reset()
            rtt = nil
            decodeFPS = 0
            publish()
        }
        flushes.forEach { $0() }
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
