import Foundation
import Network
import Observation
import UIKit

struct LogEntry: Identifiable, Sendable {
    let id = UUID()
    let date: Date
    let severity: TransportEvent.Severity
    let text: String
}

@MainActor
@Observable
final class Phase0Model {
    // Identity
    private(set) var identity: DeviceIdentity?
    private(set) var identityError: String?

    // Network
    private(set) var addresses: [InterfaceAddress] = []
    var selectedAddress: String?

    // Listeners
    var senderFingerprintText = ""
    private(set) var mtlsRunning = false
    private(set) var mtlsStatus = "Stopped"
    private(set) var usbStatus = "Not started"
    private(set) var usbListening = false

    // Log
    private(set) var log: [LogEntry] = []

    // Display session
    private(set) var snapshot: SessionSnapshot
    /// Whether the corner status pill is expanded.
    var statusExpanded = true
    /// Called when the session phase changes (UIKit root swaps idle ⇄ streaming).
    @ObservationIgnored var onPhaseChange: ((SessionSnapshot.Phase) -> Void)?

    let controller: DisplaySessionController
    private let store = IdentityStore()
    private static let senderPinKey = "phase0.senderFingerprint"

    var isRunningTests: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    init() {
        senderFingerprintText = UserDefaults.standard.string(forKey: Self.senderPinKey) ?? ""
        let bounds = UIScreen.main.bounds
        let geometry = DisplayGeometry(points: bounds.size, scale: UIScreen.main.scale)
        snapshot = SessionSnapshot(geometry: geometry)
        let sink = EventSink()
        controller = DisplaySessionController(geometry: geometry, events: sink.handler)
        sink.target = eventHandler()
        // `DispatchQueue.main.async` is strictly FIFO (unstructured `Task`s are not), so rapid
        // `streaming` → `idle` → `handshaking` transitions are applied in order.
        controller.onSnapshot = { [weak self] snap in
            DispatchQueue.main.async { self?.apply(snap) }
        }
    }

    private func apply(_ snap: SessionSnapshot) {
        let oldPhase = snapshot.phase
        snapshot = snap
        if snap.phase == .streaming && oldPhase != .streaming { statusExpanded = true }
        if snap.phase != oldPhase { onPhaseChange?(snap.phase) }
    }

    func disconnect() {
        controller.disconnect()
    }

    var parsedSenderPin: SPKIFingerprint? { SPKIFingerprint(string: senderFingerprintText) }

    var probeHost: String? {
        selectedAddress ?? addresses.first?.address
    }

    var probeCommand: String {
        let host = probeHost ?? "<ipad_ip>"
        let fp = identity?.fingerprint.base64URL ?? "<receiver_spki_b64url>"
        let id = identity?.deviceID ?? "<receiver_id>"
        return "cargo run --example phase0_mtls_probe -- --host \(host) --port \(Wire.streamingPort) --peer-fp \(fp) --expected-id \(id)"
    }

    func onAppear() {
        guard !isRunningTests else { return }
        if identity == nil { loadIdentity() }
        refreshAddresses()
        if !controller.isUSBListening { startUSB() }
    }

    func loadIdentity() {
        do {
            identity = try store.loadOrCreate()
            identityError = nil
            if let identity {
                append(.info, "identity ready: \(identity.backing.displayName), id=\(identity.deviceID), spki=\(identity.fingerprint.short)")
            }
        } catch {
            identityError = "\(error)"
            append(.failure, "identity error: \(error)")
        }
    }

    func regenerateIdentity() {
        stopMTLS()
        do {
            identity = try store.regenerate()
            identityError = nil
            append(.info, "identity regenerated: \(identity!.backing.displayName), spki=\(identity!.fingerprint.short)")
        } catch {
            identity = nil
            identityError = "\(error)"
            append(.failure, "identity error: \(error)")
        }
    }

    func refreshAddresses() {
        addresses = NetworkInterfaces.ipv4Addresses()
        if let selected = selectedAddress, !addresses.contains(where: { $0.address == selected }) {
            selectedAddress = nil
        }
    }

    func pasteSenderFingerprint() {
        if let text = UIPasteboard.general.string {
            senderFingerprintText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func copyProbeCommand() {
        UIPasteboard.general.string = probeCommand
        append(.info, "probe command copied")
    }

    func copy(_ text: String) {
        UIPasteboard.general.string = text
    }

    func toggleMTLS() {
        mtlsRunning ? stopMTLS() : startMTLS()
    }

    func startMTLS() {
        guard let identity else {
            append(.failure, "cannot start: no identity")
            return
        }
        guard let pin = parsedSenderPin else {
            append(.warning, "cannot start: sender_fp must be 32-byte base64url (43 chars)")
            return
        }
        UserDefaults.standard.set(senderFingerprintText, forKey: Self.senderPinKey)
        do {
            try controller.startWiFi(identity: identity, authorizedSenderPins: [pin])
            mtlsRunning = true
            mtlsStatus = "Starting…"
            append(.info, "authorized sender pin \(pin.short)")
        } catch {
            mtlsStatus = "Failed: \(error)"
            append(.failure, "mTLS start failed: \(error)")
        }
    }

    func stopMTLS() {
        controller.stopWiFi()
        mtlsRunning = false
        mtlsStatus = "Stopped"
    }

    func startUSB() {
        do {
            try controller.startUSB(receiverID: identity?.deviceID)
            usbStatus = "Starting…"
        } catch {
            usbStatus = "Failed closed: \(error)"
            append(.failure, "USB loopback start failed: \(error)")
        }
    }

    func clearLog() { log.removeAll() }

    // MARK: Scene lifecycle

    func sceneDidBecomeActive() {
        guard !isRunningTests else { return }
        controller.sceneDidBecomeActive()
    }

    func sceneWillEnterForeground() {
        guard !isRunningTests else { return }
        controller.sceneWillEnterForeground()
    }

    func sceneWillResignActive() {
        controller.sceneWillResignActive()
    }

    private func eventHandler() -> TransportEventHandler {
        { [weak self] event in
            DispatchQueue.main.async { self?.handle(event) }
        }
    }

    private func handle(_ event: TransportEvent) {
        switch event {
        case .listenerReady(let name, let port):
            if name == MTLSListener.name { mtlsRunning = true; mtlsStatus = "Listening on :\(port) (TLS 1.3, \(Wire.alpnStreaming))" }
            if name == USBLoopbackListener.name { usbStatus = "Listening on 127.0.0.1:\(port) (loopback only)"; usbListening = true }
        case .listenerFailed(let name, let detail):
            if name == MTLSListener.name { mtlsStatus = "Failed: \(detail)"; mtlsRunning = false }
            if name == USBLoopbackListener.name { usbStatus = "Failed closed: \(detail)"; usbListening = false }
        default:
            break
        }
        append(event.severity, event.logLine)
    }

    private func append(_ severity: TransportEvent.Severity, _ text: String) {
        log.append(LogEntry(date: Date(), severity: severity, text: text))
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }
}

/// Lets the controller be created before `self` is fully initialized, then forwards events.
private final class EventSink: @unchecked Sendable {
    private let lock = NSLock()
    private var _target: TransportEventHandler?

    var target: TransportEventHandler? {
        get { lock.lock(); defer { lock.unlock() }; return _target }
        set { lock.lock(); _target = newValue; lock.unlock() }
    }

    var handler: TransportEventHandler {
        { [self] event in target?(event) }
    }
}
