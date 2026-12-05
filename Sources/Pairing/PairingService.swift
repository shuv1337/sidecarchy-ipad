import Foundation
import Network
import Observation

enum PairingState: Equatable {
    case scanning
    case waitingForComputer(ephemeralPort: UInt16, localEndpoints: [String], iPadName: String,
                            iPadShortFingerprint: String, senderShortFingerprint: String, secondsRemaining: Int)
    case awaitingConfirmation(iPadShortFingerprint: String, senderShortFingerprint: String)
    case paired(PairedSender)
    case failed(String)
}

/// Linux dials this short-lived listener. Only the TLS peer pinned by the QR can receive the
/// one-time commit, and only that same connection can acknowledge it.
@MainActor
@Observable
final class PairingService {
    static let serviceType = "_sidecarchy-pair._tcp"
    static let pinConflictMessage = "Conflict: this computer ID is already paired with a different key — unpair it first"

    struct Configuration {
        var timeout: TimeInterval = 120
        var loopbackOnly = false
    }

    private struct Commit: Encodable {
        let type = "pairCommit"
        let tok: String
        let receiver_id: String
        let name: String
        let stream_port: UInt16
    }

    private struct Ack: Decodable {
        let type: String
        let status: String
        let sender_id: String
        let host_name: String
    }

    private(set) var state: PairingState = .scanning
    private(set) var localEndpoints: [String] = []
    private(set) var secondsRemaining = 0
    var isListening: Bool { listener != nil }
    var port: UInt16? { listener?.port?.rawValue }
    var pendingHandshakeCount: Int { pending.count }

    private let store: PairedSendersStore
    private let configuration: Configuration
    @ObservationIgnored var onPaired: ((PairedSender) -> Void)?
    @ObservationIgnored private var uri: PairingURI?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var pending: [ObjectIdentifier: NWConnection] = [:]
    @ObservationIgnored private var selected: NWConnection?
    @ObservationIgnored private var reader = FrameReader(maxLength: Framing.pairingMax)
    @ObservationIgnored private var timer: DispatchSourceTimer?
    @ObservationIgnored private var deadline: DispatchTime = .now()

    init(store: PairedSendersStore, configuration: Configuration = Configuration()) {
        self.store = store
        self.configuration = configuration
    }

    deinit {
        timer?.cancel()
        listener?.cancel()
        selected?.forceCancel()
        for connection in pending.values { connection.forceCancel() }
    }

    static func service(name: String, tag: String) -> NWListener.Service {
        NWListener.Service(
            name: PairingNames.device(name), type: serviceType,
            txtRecord: NWTXTRecord(["v": "1", "pair": tag])
        )
    }

    func start(text: String, identity: DeviceIdentity, name: String, streamingPort: UInt16) {
        cancel()
        guard let parsed = PairingURI(text) else {
            fail("This is not a valid Sidecarchy pairing code.")
            return
        }
        do {
            try store.validatePin(senderID: parsed.sid, fingerprint: parsed.sfp)
        } catch PairedSendersStore.StoreError.pinConflict {
            fail(Self.pinConflictMessage)
            return
        } catch {
            fail("Could not read paired computers from the Keychain.")
            return
        }
        guard let localIdentity = identity.makeSecIdentity(), streamingPort != 0 else {
            fail("This iPad could not prepare its pairing identity or streaming port.")
            return
        }

        uri = parsed
        let gen = generation
        let name = PairingNames.device(name)
        let pins = PinSet([parsed.sfp])
        let tls = TLSProfile.options(
            identity: localIdentity, alpn: [Wire.alpnPairing], requirePeerCertificate: true,
            verifyQueue: .main,
            verify: { verdict in
                if case .authorized = verdict { return true }
                return false
            },
            pins: { pins }
        )
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        if configuration.loopbackOnly {
            params.requiredInterfaceType = .loopback
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        }
        do {
            let listener = try NWListener(using: params, on: .any)
            if !configuration.loopbackOnly {
                listener.service = Self.service(name: name, tag: parsed.pairTag)
            }
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen else { return }
                    switch state {
                    case .ready:
                        self.tick(identity: identity, name: name)
                    case .failed, .waiting:
                        self.fail("Could not listen for pairing. Check Local Network access in Settings.")
                    case .cancelled:
                        self.fail("The pairing listener stopped.")
                    default:
                        break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen else {
                        connection.forceCancel()
                        return
                    }
                    self.accept(connection, identity: identity, name: name, streamingPort: streamingPort, pins: pins)
                }
            }
            self.listener = listener
            deadline = .now() + configuration.timeout
            listener.start(queue: .main)
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: min(deadline, .now() + 1))
            timer.setEventHandler { [weak self] in
                guard let self, self.generation == gen else { return }
                self.tick(identity: identity, name: name)
            }
            self.timer = timer
            timer.resume()
        } catch {
            fail("Could not start the pairing listener.")
        }
    }

    func cancel() {
        tearDown()
        state = .scanning
    }

    private func tick(identity: DeviceIdentity, name: String) {
        guard checkDeadline() else { return }
        timer?.schedule(deadline: min(deadline, .now() + 1))
        let now = DispatchTime.now().uptimeNanoseconds
        let end = deadline.uptimeNanoseconds
        secondsRemaining = Int(((Double(end) - Double(now)) / 1e9).rounded(.up))
        guard selected == nil, let port, let uri else { return }
        localEndpoints = NetworkInterfaces.manualEndpoints(port: port)
        state = .waitingForComputer(ephemeralPort: port, localEndpoints: localEndpoints, iPadName: name,
                                    iPadShortFingerprint: identity.fingerprint.short,
                                    senderShortFingerprint: uri.sfp.short, secondsRemaining: secondsRemaining)
    }

    private func checkDeadline() -> Bool {
        guard DispatchTime.now() < deadline else {
            fail("The pairing code expired. Generate a new code on your computer.")
            return false
        }
        return true
    }

    private func accept(_ connection: NWConnection, identity: DeviceIdentity, name: String,
                        streamingPort: UInt16, pins: PinSet) {
        guard selected == nil, pending.count < MTLSListener.defaultMaxPendingHandshakes, checkDeadline() else {
            connection.forceCancel()
            return
        }
        let id = ObjectIdentifier(connection)
        pending[id] = connection
        DispatchQueue.main.asyncAfter(deadline: .now() + MTLSListener.defaultHandshakeTimeout) { [weak self, weak connection] in
            guard let self, let connection, self.pending[id] === connection else { return }
            self.drop(connection)
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.pending[id] === connection else { return }
                switch state {
                case .ready:
                    self.pending[id] = nil
                    self.commit(connection, identity: identity, name: name, streamingPort: streamingPort, pins: pins)
                case .failed, .waiting, .cancelled:
                    self.drop(connection)
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func commit(_ connection: NWConnection, identity: DeviceIdentity, name: String,
                        streamingPort: UInt16, pins: PinSet) {
        guard selected == nil, checkDeadline(),
              let facts = TLSProfile.handshakeFacts(of: connection), facts.isTLS13, facts.alpn == Wire.alpnPairing,
              case .authorized(let verifiedPin) = TLSProfile.verdict(forChain: facts.peerChain, pins: pins),
              let token = uri?.tok, let expectedPin = uri?.sfp, verifiedPin == expectedPin
        else {
            drop(connection)
            return
        }
        selected = connection
        listener?.service = nil
        connection.stateUpdateHandler = nil
        for extra in Array(pending.values) { drop(extra) }
        let commit = Commit(tok: token, receiver_id: identity.deviceID, name: name, stream_port: streamingPort)
        do {
            let frame = try Framing.frame(JSONEncoder().encode(commit), maxLength: Framing.pairingMax)
            uri?.clearToken()
            state = .awaitingConfirmation(iPadShortFingerprint: identity.fingerprint.short,
                                          senderShortFingerprint: verifiedPin.short)
            connection.send(content: frame, completion: .contentProcessed { [weak self, weak connection] error in
                MainActor.assumeIsolated {
                    guard let self, let connection, self.selected === connection else { return }
                    if error == nil { self.receiveAck(from: connection) }
                    else { self.fail("Could not send the pairing request.") }
                }
            })
        } catch {
            fail("Could not prepare the pairing request.")
        }
    }

    private func receiveAck(from connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Framing.pairingMax + Framing.headerLength) {
            [weak self, weak connection] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.selected === connection, self.checkDeadline() else { return }
                do {
                    let frames = try self.reader.push(data ?? Data())
                    if let ack = frames.first {
                        guard frames.count == 1, self.reader.bufferedByteCount == 0 else {
                            self.fail("The computer sent an invalid pairing acknowledgment.")
                            return
                        }
                        self.finish(ack)
                    } else if complete || error != nil {
                        self.fail("The computer disconnected before confirming pairing.")
                    } else {
                        self.receiveAck(from: connection)
                    }
                } catch {
                    self.fail("The computer sent an invalid pairing acknowledgment.")
                }
            }
        }
    }

    private func finish(_ payload: Data) {
        guard let uri, let ack = try? JSONDecoder().decode(Ack.self, from: payload),
              ack.type == "pairAck", ack.status == "ok", ack.sender_id == uri.sid else {
            fail("The computer sent an invalid pairing acknowledgment.")
            return
        }
        let sender = PairedSender(senderID: uri.sid, spkiSHA256: uri.sfp, displayName: PairingNames.sender(ack.host_name), pairedAt: Date())
        do {
            try store.upsert(sender)
            tearDown()
            state = .paired(sender)
            onPaired?(sender)
        } catch PairedSendersStore.StoreError.pinConflict {
            fail(Self.pinConflictMessage)
        } catch {
            fail("Could not save this computer to the Keychain.")
        }
    }

    private func drop(_ connection: NWConnection) {
        pending[ObjectIdentifier(connection)] = nil
        connection.stateUpdateHandler = nil
        connection.forceCancel()
    }

    private func fail(_ message: String) {
        tearDown()
        state = .failed(message)
    }

    private func tearDown() {
        generation &+= 1
        timer?.cancel()
        timer = nil
        listener?.cancel()
        listener = nil
        if let selected { drop(selected) }
        selected = nil
        for connection in Array(pending.values) { drop(connection) }
        reader = FrameReader(maxLength: Framing.pairingMax)
        uri?.clearToken()
        uri = nil
        localEndpoints = []
        secondsRemaining = 0
    }
}
