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

    private let store = IdentityStore()
    private var mtls: MTLSListener?
    private var usb: USBLoopbackListener?
    private static let senderPinKey = "phase0.senderFingerprint"

    var isRunningTests: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    init() {
        senderFingerprintText = UserDefaults.standard.string(forKey: Self.senderPinKey) ?? ""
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
        if usb == nil { startUSB() }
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

    private var currentHello: HelloMessage {
        let screen = UIScreen.main
        return HelloMessage(
            pixelsWide: UInt32(screen.nativeBounds.width.rounded()),
            pixelsHigh: UInt32(screen.nativeBounds.height.rounded()),
            scale: Double(screen.nativeScale),
            id: identity?.deviceID
        )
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
        let config = MTLSListener.Configuration(identity: identity, authorizedSenderPins: [pin], hello: currentHello)
        let listener = MTLSListener(configuration: config, events: eventHandler())
        do {
            try listener.start()
            mtls = listener
            mtlsRunning = true
            mtlsStatus = "Starting…"
            append(.info, "authorized sender pin \(pin.short)")
        } catch {
            mtlsStatus = "Failed: \(error)"
            append(.failure, "mTLS start failed: \(error)")
        }
    }

    func stopMTLS() {
        mtls?.stop()
        mtls = nil
        mtlsRunning = false
        mtlsStatus = "Stopped"
    }

    func startUSB() {
        let listener = USBLoopbackListener(hello: currentHello, events: eventHandler())
        do {
            try listener.start()
            usb = listener
            usbStatus = "Starting…"
        } catch {
            usbStatus = "Failed closed: \(error)"
            append(.failure, "USB loopback start failed: \(error)")
        }
    }

    func clearLog() { log.removeAll() }

    private func eventHandler() -> TransportEventHandler {
        { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
    }

    private func handle(_ event: TransportEvent) {
        switch event {
        case .listenerReady(let name, let port):
            if name == MTLSListener.name { mtlsStatus = "Listening on :\(port) (TLS 1.3, \(Wire.alpnStreaming))" }
            if name == USBLoopbackListener.name { usbStatus = "Listening on 127.0.0.1:\(port) (loopback only)"; usbListening = true }
        case .listenerFailed(let name, let detail):
            if name == MTLSListener.name { mtlsStatus = "Failed: \(detail)"; mtlsRunning = false; mtls = nil }
            if name == USBLoopbackListener.name { usbStatus = "Failed closed: \(detail)"; usbListening = false; usb = nil }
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
