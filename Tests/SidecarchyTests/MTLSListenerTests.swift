import Network
import XCTest
@testable import Sidecarchy

/// Live loopback TLS 1.3 mTLS tests: real `NWListener` ↔ `NWConnection`.
final class MTLSListenerTests: XCTestCase {
    var v: Vectors!
    var receiver: DeviceIdentity!
    var sender: DeviceIdentity!
    var rogue: DeviceIdentity!
    var recorder: EventRecorder!
    var listener: MTLSListener?
    var client: TestClient?

    override func setUpWithError() throws {
        v = try Vectors.load()
        receiver = try v.identities["receiver"]!.importIdentity(tag: "dev.shuv.sidecarchy.tests.receiver")
        sender = try v.identities["sender"]!.importIdentity(tag: "dev.shuv.sidecarchy.tests.sender")
        rogue = try v.identities["rogue"]!.importIdentity(tag: "dev.shuv.sidecarchy.tests.rogue")
        recorder = EventRecorder()
    }

    override func tearDown() {
        client?.cancel()
        listener?.stop()
        for tag in ["receiver", "sender", "rogue"] {
            IdentityStore.deleteImported(tag: "dev.shuv.sidecarchy.tests.\(tag)")
        }
    }

    private func startListener(pins: [SPKIFingerprint], identity: DeviceIdentity? = nil) throws -> UInt16 {
        let identity = identity ?? receiver!
        let hello = HelloMessage(pixelsWide: 2732, pixelsHigh: 2048, scale: 2.0, id: identity.deviceID)
        let config = MTLSListener.Configuration(port: .any, identity: identity, authorizedSenderPins: pins, hello: hello, loopbackOnly: true)
        let l = MTLSListener(configuration: config, events: recorder.handler)
        listener = l
        let ready = recorder.expectation("listener ready") { if case .listenerReady = $0 { return true } else { return false } }
        try l.start()
        wait(for: [ready], timeout: 5)
        return try XCTUnwrap(l.port)
    }

    private func connect(port: UInt16, as identity: DeviceIdentity, alpn: [String]) -> TestClient {
        let c = TestClient(tlsPort: port, identity: identity, alpn: alpn, serverPin: v.identities["receiver"]!.fingerprint)
        client = c
        c.start()
        return c
    }

    func testPositiveHandshakeHelloWelcomePing() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let accepted = recorder.expectation("accepted") { if case .accepted = $0 { return true } else { return false } }
        let c = connect(port: port, as: sender, alpn: [Wire.alpnStreaming])
        let hello = c.expectFrames(1)
        wait(for: [c.ready, accepted, hello], timeout: 10)

        let h = try XCTUnwrap(recorder.accepted().first)
        XCTAssertEqual(h.alpn, "sidecarchy-od/3")
        XCTAssertEqual(h.tlsVersion, "TLS 1.3")
        XCTAssertTrue(h.cipherSuite.hasPrefix("TLS_"), h.cipherSuite)
        XCTAssertEqual(h.peerFingerprint.short, v.identities["sender"]!.shortFP)

        let helloPayload = c.frames[0]
        XCTAssertEqual(Demux.classify(helloPayload), .control)
        let msg = try XCTUnwrap(ControlMessage(payload: helloPayload))
        XCTAssertEqual(msg.type, "hello")
        XCTAssertEqual(msg.string("id"), v.identities["receiver"]!.derivedID)
        XCTAssertEqual(msg.int("pv"), 3)
        XCTAssertEqual(msg.string("device"), "iPad")
        XCTAssertEqual(msg.string("app"), "sidecarchy-ipad")
        XCTAssertEqual(msg.fields["codecs"] as? [String], ["h264"])
        XCTAssertEqual(msg.int("pixelsWide"), 2732)

        let welcomed = recorder.expectation("welcome logged") {
            if case .controlFrame(_, "welcome", _) = $0 { return true } else { return false }
        }
        let ping = c.expectFrames(2)
        try c.send(Data(#"{"type":"welcome","pv":3,"min":1}"#.utf8))
        wait(for: [welcomed, ping], timeout: 10)
        XCTAssertEqual(controlType(c.frames[1]), "ping")

        let ponged = recorder.expectation("pong logged") {
            if case .controlFrame(_, "pong", _) = $0 { return true } else { return false }
        }
        let t = try XCTUnwrap(ControlMessage(payload: c.frames[1])?.double("t"))
        try c.send(Data(#"{"type":"pong","t":\#(t),"mt":1.0}"#.utf8))
        wait(for: [ponged], timeout: 5)
        XCTAssertTrue(recorder.rejections().isEmpty, "\(recorder.rejections())")
    }

    /// Same handshake, but the server presents an `IdentityStore`-generated identity (Secure Enclave
    /// when available, software Keychain otherwise) with our own DER certificate.
    func testHandshakeWithGeneratedReceiverIdentity() throws {
        let store = IdentityStore(tag: "dev.shuv.sidecarchy.tests.generated.\(UUID().uuidString)")
        defer { store.delete() }
        let generated = try store.loadOrCreate()
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint], identity: generated)
        let accepted = recorder.expectation("accepted") { if case .accepted = $0 { return true } else { return false } }
        let c = TestClient(tlsPort: port, identity: sender, alpn: [Wire.alpnStreaming], serverPin: generated.fingerprint)
        client = c
        c.start()
        let hello = c.expectFrames(1)
        wait(for: [c.ready, accepted, hello], timeout: 10)
        XCTAssertEqual(ControlMessage(payload: c.frames[0])?.string("id"), generated.deviceID)
        print("generated receiver identity backing: \(generated.backing.rawValue)")
    }

    func testWrongClientPinRejected() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let rejected = recorder.expectation("pin rejected") {
            if case .rejected(_, .pinMismatch, _) = $0 { return true } else { return false }
        }
        let c = connect(port: port, as: rogue, alpn: [Wire.alpnStreaming])
        wait(for: [rejected, c.failedOrClosed], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        XCTAssertTrue(c.frames.isEmpty, "rejected client must never receive hello")
    }

    func testEmptyPinSetFailsClosed() throws {
        let port = try startListener(pins: [])
        let rejected = recorder.expectation("no pins") {
            if case .rejected(_, .noAuthorizedPins, _) = $0 { return true } else { return false }
        }
        let c = connect(port: port, as: sender, alpn: [Wire.alpnStreaming])
        wait(for: [rejected, c.failedOrClosed], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        XCTAssertTrue(c.frames.isEmpty)
    }

    func testMissingALPNRejected() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let rejected = recorder.expectation("alpn missing") {
            if case .rejected(_, .alpnMissing, _) = $0 { return true } else { return false }
        }
        let c = connect(port: port, as: sender, alpn: [])
        wait(for: [rejected, c.failedOrClosed], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        XCTAssertTrue(c.frames.isEmpty, "server must close before sending hello")
    }

    func testWrongALPNRejected() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let rejected = recorder.expectation("alpn rejected") {
            if case .rejected(_, let reason, _) = $0 {
                return [.alpnMismatch, .alpnMissing, .tlsFailure].contains(reason)
            }
            return false
        }
        let c = connect(port: port, as: sender, alpn: ["sidecarchy-od/2"])
        wait(for: [rejected, c.failedOrClosed], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        XCTAssertTrue(c.frames.isEmpty)
    }

    func testClientWithoutCertificateRejected() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let rejected = recorder.expectation("no client cert") {
            if case .rejected(_, let reason, _) = $0 { return reason == .tlsFailure || reason == .noClientCertificate }
            return false
        }
        let tls = TLSProfile.options(
            identity: nil, alpn: [Wire.alpnStreaming], requirePeerCertificate: false,
            verifyQueue: .global(), verify: { _ in true }, pins: PinSet([])
        )
        let c = TestClient(port: port, parameters: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
        client = c
        c.start()
        wait(for: [rejected, c.failedOrClosed], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        XCTAssertTrue(c.frames.isEmpty)
    }

    func testPlaintextClientRejected() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let rejected = recorder.expectation("bad tls") {
            if case .rejected(_, .tlsFailure, _) = $0 { return true } else { return false }
        }
        let c = TestClient(port: port, parameters: .tcp)
        client = c
        c.start()
        wait(for: [c.ready], timeout: 5)
        c.connection.send(content: Data("GET / HTTP/1.1\r\n\r\n".utf8), completion: .idempotent)
        wait(for: [rejected], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        XCTAssertTrue(c.frames.isEmpty)
    }
}
