import Foundation
import Network
import Observation

struct LogEntry: Identifiable {
    let id = UUID()
    let date = Date()
    let text: String
}

@MainActor
@Observable
final class AppModel {
    private static let wifiKey = "encryptedWiFiEnabled"
    private static let displayNameKey = "displayName"
    private static let hasPairedKey = "hasPairedComputer"

    private(set) var identity: DeviceIdentity?
    private(set) var identityUnavailable = false
    private(set) var displayName: String
    private(set) var wifiEnabled: Bool
    private(set) var wifiListeningPort: UInt16?
    private(set) var usbReady = false
    private(set) var pairedSenders: [PairedSender] = []
    private(set) var pairedSendersUnavailable = false
    private(set) var log: [LogEntry] = []
    private(set) var snapshot: SessionSnapshot
    private(set) var preparingLocalNetwork = false
    var isPairingPresented = false
    var errorMessage: String?
    var statusExpanded = true
    @ObservationIgnored var onPhaseChange: ((SessionSnapshot.Phase) -> Void)?

    let controller: DisplaySessionController
    let pairing: PairingService
    let streamingPort: UInt16
    private let defaults: UserDefaults
    private let identityStore: IdentityStore
    private let pairedStore: PairedSendersStore
    private let primer = LocalNetworkPermissionPrimer()
    private var started = false

    init(
        defaults: UserDefaults = .standard,
        identityStore: IdentityStore = IdentityStore(),
        pairedStore: PairedSendersStore = PairedSendersStore(),
        configuration: DisplaySessionController.Configuration = .init(),
        pairingConfiguration: PairingService.Configuration = .init()
    ) {
        self.defaults = defaults
        self.identityStore = identityStore
        self.pairedStore = pairedStore
        displayName = PairingNames.device(defaults.string(forKey: Self.displayNameKey) ?? PairingNames.defaultDevice)
        wifiEnabled = defaults.bool(forKey: Self.wifiKey)
        streamingPort = configuration.wifiPort.rawValue
        pairing = PairingService(store: pairedStore, configuration: pairingConfiguration)
        let geometry = DisplayGeometry(pixelsWide: 1, pixelsHigh: 1, scale: 1)
        snapshot = SessionSnapshot(geometry: geometry)
        let sink = EventSink()
        controller = DisplaySessionController(configuration: configuration, geometry: geometry, events: sink.handler)
        sink.target = { [weak self] event in
            DispatchQueue.main.async { self?.handle(event) }
        }
        // Preserve FIFO ordering when UIKit swaps the idle and streaming controllers.
        controller.onSnapshot = { [weak self] snap in
            DispatchQueue.main.async { self?.apply(snap) }
        }
        pairing.onPaired = { [weak self] sender in self?.didPair(sender) }
    }

    func onAppear() {
        guard !isRunningTests else { return }
        start()
    }

    func start() {
        guard !started else { return }
        started = true
        loadIdentity()
        if !controller.isUSBListening { startUSB() }
    }

    func loadIdentity() {
        let reloaded = reloadPairedSenders()
        do {
            identity = try identityStore.loadOrCreate()
            identityUnavailable = false
            // If USB started while the Keychain was unavailable, update its ID once idle.
            if controller.isUSBListening, !controller.snapshot.isActive { startUSB() }
        } catch {
            identityUnavailable = true
            append("This iPad’s identity could not be loaded from the Keychain.")
        }
        guard reloaded, wifiEnabled else { return }
        if controller.isWiFiListening {
            controller.updateWiFiPins(pairedSenders.map(\.spkiSHA256))
        } else {
            startWiFi()
        }
    }

    func setWiFiEnabled(_ enabled: Bool) {
        wifiEnabled = enabled
        defaults.set(enabled, forKey: Self.wifiKey)
        if enabled {
            if !controller.isWiFiListening { startWiFi() }
        } else {
            wifiListeningPort = nil
            controller.stopWiFi()
        }
    }

    func setDisplayName(_ value: String) {
        let name = PairingNames.device(value)
        guard displayName != name else { return }
        displayName = name
        defaults.set(name, forKey: Self.displayNameKey)
        controller.updateWiFiName(name)
    }

    func openPairing() {
        pairing.cancel()
        preparingLocalNetwork = true
        primer.start { [weak self] in self?.continueToScanner() }
        isPairingPresented = true
    }

    func continueToScanner() {
        primer.stop()
        preparingLocalNetwork = false
    }

    func submitPairingCode(_ text: String) {
        guard let identity else { return }
        continueToScanner()
        pairing.start(text: text.trimmingCharacters(in: .whitespacesAndNewlines), identity: identity,
                      name: displayName, streamingPort: streamingPort)
    }

    func endPairing() {
        continueToScanner()
        pairing.cancel()
        isPairingPresented = false
    }

    func unpair(_ sender: PairedSender) {
        do {
            guard let removed = try pairedStore.remove(senderID: sender.senderID) else { return }
            if !reloadPairedSenders() {
                pairedSenders.removeAll { $0.senderID == removed.senderID }
            }
            controller.updateWiFiPins(pairedSenders.map(\.spkiSHA256), revoking: removed.spkiSHA256)
            append("Computer unpaired (\(removed.spkiSHA256.short)).")
        } catch {
            errorMessage = "Sidecarchy could not remove this computer from the Keychain."
        }
    }

    func disconnect() { controller.disconnect() }

    func sceneDidBecomeActive() {
        guard !isRunningTests else { return }
        controller.sceneDidBecomeActive()
    }

    func sceneWillEnterForeground() {
        guard !isRunningTests else { return }
        controller.sceneWillEnterForeground()
    }

    func sceneWillResignActive() { controller.sceneWillResignActive() }

    func sceneDidEnterBackground(flushed: @escaping @Sendable () -> Void) {
        endPairing()
        controller.sceneDidEnterBackground(flushed: flushed)
    }

    private var isRunningTests: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    private func didPair(_ sender: PairedSender) {
        let isFirstPairing = !defaults.bool(forKey: Self.hasPairedKey) && pairedSenders.isEmpty
        if !reloadPairedSenders() {
            pairedSenders.removeAll { $0.senderID == sender.senderID }
            pairedSenders.append(sender)
            pairedSenders.sort(by: PairedSender.newestFirst)
        }
        defaults.set(true, forKey: Self.hasPairedKey)
        controller.updateWiFiPins(pairedSenders.map(\.spkiSHA256))
        if isFirstPairing { setWiFiEnabled(true) }
        append("Computer paired (\(sender.spkiSHA256.short)).")
    }

    private func reloadPairedSenders() -> Bool {
        do {
            pairedSenders = try pairedStore.loadAll()
            pairedSendersUnavailable = false
            return true
        } catch {
            pairedSendersUnavailable = true
            append("Paired computers could not be reloaded from the Keychain.")
            return false
        }
    }

    private func startUSB() {
        do {
            try controller.startUSB(receiverID: identity?.deviceID)
        } catch {
            usbReady = false
            append("Could not start USB-C receive.")
        }
    }

    private func startWiFi() {
        guard let identity else { return }
        do {
            try controller.startWiFi(identity: identity, authorizedSenderPins: pairedSenders.map(\.spkiSHA256), name: displayName)
        } catch {
            wifiListeningPort = nil
            append("Could not start encrypted Wi-Fi receive.")
        }
    }

    private func apply(_ snap: SessionSnapshot) {
        let oldPhase = snapshot.phase
        snapshot = snap
        if snap.phase == .streaming {
            if isPairingPresented || pairing.isListening { endPairing() }
            if oldPhase != .streaming { statusExpanded = true }
        }
        if snap.phase != oldPhase { onPhaseChange?(snap.phase) }
    }

    private func handle(_ event: TransportEvent) {
        switch event {
        case .listenerReady(MTLSListener.name, let port):
            if wifiEnabled && controller.wifiPort == port { wifiListeningPort = port }
        case .listenerReady(USBLoopbackListener.name, _):
            usbReady = true
        case .listenerFailed(MTLSListener.name, _):
            if !controller.isWiFiListening { wifiListeningPort = nil }
        case .listenerFailed(USBLoopbackListener.name, _):
            if !controller.isUSBListening { usbReady = false }
        default:
            break
        }
        append(event.logLine)
    }

    private func append(_ text: String) {
        log.append(LogEntry(text: text))
        if log.count > 60 { log.removeFirst() }
    }
}

/// Allows the controller to be created before `self` is fully initialized.
private final class EventSink: @unchecked Sendable {
    private let lock = NSLock()
    private var _target: TransportEventHandler?

    var target: TransportEventHandler? {
        get { lock.withLock { _target } }
        set { lock.withLock { _target = newValue } }
    }

    var handler: TransportEventHandler { { [self] event in target?(event) } }
}
