import Foundation
import Network
import XCTest
@testable import Sidecarchy

// MARK: Vectors

struct VectorIdentity {
    let label: String
    let serial: Data
    let rawPublicKey: Data
    let spkiDER: Data
    let spkiSHA256Hex: String
    let spkiSHA256B64URL: String
    let shortFP: String
    let derivedID: String
    let sanDNS: String
    let certDER: Data
    let pkcs8DER: Data
}

struct Vectors {
    let json: [String: Any]
    let prefixHex: String
    let alpnStreaming: String
    let alpnPairing: String
    let identities: [String: VectorIdentity]
    let pairingTags: [(tok: Data, tokB64URL: String, tag: String)]
    let wire: [String: Any]

    static func load(file: StaticString = #filePath, line: UInt = #line) throws -> Vectors {
        let bundle = Bundle(for: BundleToken.self)
        let url = try XCTUnwrap(bundle.url(forResource: "phase0-vectors", withExtension: "json"), "phase0-vectors.json missing from test bundle", file: file, line: line)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var identities: [String: VectorIdentity] = [:]
        for (name, value) in try XCTUnwrap(json["identities"] as? [String: [String: Any]]) {
            identities[name] = VectorIdentity(
                label: value["label"] as! String,
                serial: Hex.decode(value["serial_hex"] as! String)!,
                rawPublicKey: Hex.decode(value["raw_public_key_sec1_hex"] as! String)!,
                spkiDER: Hex.decode(value["spki_der_hex"] as! String)!,
                spkiSHA256Hex: value["spki_sha256_hex"] as! String,
                spkiSHA256B64URL: value["spki_sha256_b64url"] as! String,
                shortFP: value["spki_short_fp"] as! String,
                derivedID: value["derived_id"] as! String,
                sanDNS: value["san_dns"] as! String,
                certDER: Data(base64Encoded: value["cert_der_b64"] as! String)!,
                pkcs8DER: Data(base64Encoded: value["private_key_pkcs8_der_b64"] as! String)!
            )
        }
        let tags = try XCTUnwrap(json["pairing_tags"] as? [[String: Any]]).map {
            (tok: Hex.decode($0["tok_bytes_hex"] as! String)!, tokB64URL: $0["tok_b64url"] as! String, tag: $0["pair_tag_hex"] as! String)
        }
        return Vectors(
            json: json,
            prefixHex: json["spki_p256_prefix_hex"] as! String,
            alpnStreaming: json["alpn_streaming"] as! String,
            alpnPairing: json["alpn_pairing"] as! String,
            identities: identities,
            pairingTags: tags,
            wire: json["wire_pv3"] as! [String: Any]
        )
    }
}

private final class BundleToken {}

extension VectorIdentity {
    /// Extracts the 32-byte scalar from the PKCS#8 `PrivateKeyInfo` and returns the X9.63
    /// `04 || X || Y || D` encoding expected by `SecKeyCreateWithData`.
    func x963PrivateKey() throws -> Data {
        let info = try DER.parseExact(Array(pkcs8DER))
        let fields = try info.children()
        guard fields.count >= 3, fields[2].tag == DER.Tag.octetString else { throw DER.ParseError("bad PKCS#8") }
        let ecPrivateKey = try DER.parseExact(Array(fields[2].content))
        let ecFields = try ecPrivateKey.children()
        guard ecFields.count >= 2, ecFields[1].tag == DER.Tag.octetString, ecFields[1].content.count == 32 else {
            throw DER.ParseError("bad ECPrivateKey")
        }
        return rawPublicKey + Data(ecFields[1].content)
    }

    func importIdentity(tag: String) throws -> DeviceIdentity {
        try IdentityStore.importSoftwareIdentity(x963PrivateKey: x963PrivateKey(), certificateDER: certDER, tag: tag)
    }

    var fingerprint: SPKIFingerprint { SPKIFingerprint(spkiDER: spkiDER) }
}

// MARK: Event recording

final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TransportEvent] = []
    private var waiters: [(predicate: (TransportEvent) -> Bool, expectation: XCTestExpectation)] = []

    var handler: TransportEventHandler {
        { [self] event in self.record(event) }
    }

    var all: [TransportEvent] {
        lock.lock(); defer { lock.unlock() }
        return events
    }

    private func record(_ event: TransportEvent) {
        lock.lock()
        events.append(event)
        let matched = waiters.filter { $0.predicate(event) }
        waiters.removeAll { w in matched.contains { $0.expectation === w.expectation } }
        lock.unlock()
        matched.forEach { $0.expectation.fulfill() }
    }

    func expectation(_ description: String, where predicate: @escaping (TransportEvent) -> Bool) -> XCTestExpectation {
        let exp = XCTestExpectation(description: description)
        lock.lock()
        if events.contains(where: predicate) {
            lock.unlock()
            exp.fulfill()
            return exp
        }
        waiters.append((predicate, exp))
        lock.unlock()
        return exp
    }

    func accepted() -> [AcceptedHandshake] {
        all.compactMap { if case .accepted(let h) = $0 { return h } else { return nil } }
    }

    func rejections() -> [RejectReason] {
        all.compactMap { if case .rejected(_, let r, _) = $0 { return r } else { return nil } }
    }
}

// MARK: Test clients

/// Minimal pv-3 sender-side client used to exercise the listeners.
final class TestClient: @unchecked Sendable {
    let connection: NWConnection
    private let queue = DispatchQueue(label: "dev.shuv.sidecarchy.tests.client")
    private let lock = NSLock()
    private var reader = FrameReader(maxLength: Framing.receiverToSenderMax)
    private var _frames: [Data] = []
    private var _states: [String] = []
    private var frameWaiters: [(count: Int, expectation: XCTestExpectation)] = []
    let ready = XCTestExpectation(description: "client ready")
    let failedOrClosed = XCTestExpectation(description: "client failed or closed")

    init(port: UInt16, parameters: NWParameters) {
        connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        failedOrClosed.assertForOverFulfill = false
        ready.assertForOverFulfill = false
    }

    convenience init(tlsPort port: UInt16, identity: DeviceIdentity, alpn: [String], serverPin: SPKIFingerprint) {
        let tls = TLSProfile.options(
            identity: identity.makeSecIdentity(),
            alpn: alpn,
            requirePeerCertificate: false,
            verifyQueue: DispatchQueue(label: "dev.shuv.sidecarchy.tests.verify"),
            verify: { verdict in
                if case .authorized = verdict { return true }
                return false
            },
            pins: PinSet([serverPin])
        )
        self.init(port: port, parameters: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
    }

    var frames: [Data] {
        lock.lock(); defer { lock.unlock() }
        return _frames
    }

    var states: [String] {
        lock.lock(); defer { lock.unlock() }
        return _states
    }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            lock.lock(); _states.append("\(state)"); lock.unlock()
            switch state {
            case .ready:
                ready.fulfill()
                receive()
            case .failed, .cancelled, .waiting:
                failedOrClosed.fulfill()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func expectFrames(_ count: Int) -> XCTestExpectation {
        let exp = XCTestExpectation(description: "\(count) frame(s)")
        lock.lock()
        if _frames.count >= count {
            lock.unlock()
            exp.fulfill()
        } else {
            frameWaiters.append((count, exp))
            lock.unlock()
        }
        return exp
    }

    func send(_ payload: Data) throws {
        connection.send(content: try Framing.frame(payload, maxLength: Framing.senderToReceiverMax), completion: .idempotent)
    }

    func cancel() { connection.cancel() }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, isComplete, error in
            if let data {
                lock.lock()
                let new = (try? reader.push(data)) ?? []
                _frames.append(contentsOf: new)
                let total = _frames.count
                let done = frameWaiters.filter { $0.count <= total }
                frameWaiters.removeAll { $0.count <= total }
                lock.unlock()
                done.forEach { $0.expectation.fulfill() }
            }
            if error != nil || isComplete {
                failedOrClosed.fulfill()
                return
            }
            receive()
        }
    }
}

func controlType(_ payload: Data) -> String? {
    ControlMessage(payload: payload)?.type
}
