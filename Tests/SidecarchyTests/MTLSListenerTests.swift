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
    var extraClients: [TestClient] = []

    override func setUpWithError() throws {
        v = try Vectors.load()
        receiver = try v.identities["receiver"]!.importIdentity(tag: "dev.shuv.sidecarchy.tests.receiver")
        sender = try v.identities["sender"]!.importIdentity(tag: "dev.shuv.sidecarchy.tests.sender")
        rogue = try v.identities["rogue"]!.importIdentity(tag: "dev.shuv.sidecarchy.tests.rogue")
        recorder = EventRecorder()
    }

    override func tearDown() {
        client?.cancel()
        extraClients.forEach { $0.cancel() }
        listener?.stop()
        for tag in ["receiver", "sender", "rogue"] {
            IdentityStore.deleteImported(tag: "dev.shuv.sidecarchy.tests.\(tag)")
        }
    }

    private func startListener(
        pins: [SPKIFingerprint],
        identity: DeviceIdentity? = nil,
        maxPendingHandshakes: Int = MTLSListener.defaultMaxPendingHandshakes,
        handshakeTimeout: TimeInterval = MTLSListener.defaultHandshakeTimeout
    ) throws -> UInt16 {
        let identity = identity ?? receiver!
        let hello = HelloMessage(pixelsWide: 2732, pixelsHigh: 2048, scale: 2.0, id: identity.deviceID)
        var config = MTLSListener.Configuration(port: .any, identity: identity, authorizedSenderPins: pins, hello: hello, loopbackOnly: true)
        config.maxPendingHandshakes = maxPendingHandshakes
        config.handshakeTimeout = handshakeTimeout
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
        wait(for: [rejected, c.terminal], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        assertRejectedWithoutBytes(c)
    }

    func testEmptyPinSetFailsClosed() throws {
        let port = try startListener(pins: [])
        let rejected = recorder.expectation("no pins") {
            if case .rejected(_, .noAuthorizedPins, _) = $0 { return true } else { return false }
        }
        let c = connect(port: port, as: sender, alpn: [Wire.alpnStreaming])
        wait(for: [rejected, c.terminal], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        assertRejectedWithoutBytes(c)
    }

    func testMissingALPNRejected() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let rejected = recorder.expectation("alpn missing") {
            if case .rejected(_, .alpnMissing, _) = $0 { return true } else { return false }
        }
        let c = connect(port: port, as: sender, alpn: [])
        wait(for: [rejected, c.terminal], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        assertRejectedWithoutBytes(c)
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
        wait(for: [rejected, c.terminal], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        assertRejectedWithoutBytes(c)
    }

    func testClientWithoutCertificateRejected() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let rejected = recorder.expectation("no client cert") {
            if case .rejected(_, let reason, _) = $0 { return reason == .tlsFailure || reason == .noClientCertificate }
            return false
        }
        let tls = TLSProfile.options(
            identity: nil, alpn: [Wire.alpnStreaming], requirePeerCertificate: false,
            verifyQueue: .global(), verify: { _ in true }, pins: { PinSet([]) }
        )
        let c = TestClient(port: port, parameters: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
        client = c
        c.start()
        wait(for: [rejected, c.terminal], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        assertRejectedWithoutBytes(c)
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
        wait(for: [rejected, c.terminal], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        // A plaintext peer must receive either zero bytes or exactly one complete 7-byte TLS Alert record (no trailing bytes).
        let raw = c.rawBytes
        if !raw.isEmpty {
            XCTAssertEqual(raw.count, 7, "expected exact 7-byte TLS alert record, got \(raw.count) bytes: \(Hex.encode(raw))")
            if raw.count == 7 {
                XCTAssertEqual(raw[0], 0x15, "expected TLS alert content type 0x15")
                XCTAssertEqual(raw[1], 0x03, "expected TLS record major version 0x03")
                XCTAssertTrue((0x01...0x03).contains(raw[2]), "expected TLS record minor version 0x01..0x03, got \(raw[2])")
                XCTAssertEqual(raw[3], 0x00, "expected 2-byte alert length high byte 0x00")
                XCTAssertEqual(raw[4], 0x02, "expected 2-byte alert length low byte 0x02")
                XCTAssertTrue(raw[5] == 0x01 || raw[5] == 0x02, "expected TLS alert level warning/fatal, got \(raw[5])")
            }
        }
        XCTAssertTrue(c.frames.isEmpty)
    }

    // MARK: Profile enforcement (single leaf, P-256 SPKI, TLS 1.3 only)

    func testTLS12OnlyClientRejected() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let rejected = recorder.expectation("TLS 1.2 rejected") {
            if case .rejected(_, let reason, _) = $0 { return reason == .tlsFailure || reason == .notTLS13 }
            return false
        }
        let c = TestClient(
            tlsPort: port, localIdentity: sender.makeSecIdentity(), alpn: [Wire.alpnStreaming],
            serverPin: v.identities["receiver"]!.fingerprint
        ) { sec in
            sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
            sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
        }
        client = c
        c.start()
        wait(for: [rejected, c.terminal], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        assertRejectedWithoutBytes(c)
        XCTAssertFalse(c.states.contains("ready"), "TLS 1.2 handshake must never complete: \(c.states)")
        XCTAssertEqual(c.tlsRejection, errSSLPeerProtocolVersion, "server must answer a TLS 1.2-only ClientHello with protocol_version: \(c.states)")
    }

    func testMultiCertificateChainRejected() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let rejected = recorder.expectation("chain rejected") {
            if case .rejected(_, .chainNotSingleLeaf, _) = $0 { return true } else { return false }
        }
        // The pinned sender leaf, followed by an extra (unpinned) certificate.
        let extra = try XCTUnwrap(SecCertificateCreateWithData(nil, v.identities["rogue"]!.certDER as CFData))
        let leaf = try XCTUnwrap(SecCertificateCreateWithData(nil, v.identities["sender"]!.certDER as CFData))
        let chained = sec_identity_create_with_certificates(sender.secIdentity, [leaf, extra] as CFArray)
        let c = TestClient(tlsPort: port, localIdentity: chained, alpn: [Wire.alpnStreaming], serverPin: v.identities["receiver"]!.fingerprint)
        client = c
        c.start()
        wait(for: [rejected, c.terminal], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty, "a pinned leaf with extra chain certificates must not be accepted")
        assertRejectedWithoutBytes(c)
    }

    func testNonP256ClientRejectedEvenIfItsHashIsPinned() throws {
        let tag = "dev.shuv.sidecarchy.tests.p384.\(UUID().uuidString)"
        defer { IdentityStore.deleteImported(tag: tag) }
        let p384 = try OffProfileIdentity.p384(tag: tag)
        // Pin the P-384 SPKI hash itself: the profile check must still refuse it before hashing matters.
        let port = try startListener(pins: [SPKIFingerprint(spkiDER: p384.spkiDER), v.identities["sender"]!.fingerprint])
        let rejected = recorder.expectation("non-P-256 rejected") {
            if case .rejected(_, let reason, _) = $0 { return reason == .notP256SPKI || reason == .tlsFailure }
            return false
        }
        let c = connect(port: port, as: p384, alpn: [Wire.alpnStreaming])
        wait(for: [rejected, c.terminal], timeout: 10)
        XCTAssertTrue(recorder.accepted().isEmpty)
        XCTAssertTrue(recorder.rejections().contains(.notP256SPKI), "\(recorder.rejections())")
        assertRejectedWithoutBytes(c)
    }

    // MARK: Wire values stamped by the listener

    func testListenerStampsStreamingHello() throws {
        let bogus = HelloMessage(pixelsWide: 10, pixelsHigh: 20, scale: 1.0, id: "not-the-receiver", pv: nil)
        let config = MTLSListener.Configuration(port: .any, identity: receiver, authorizedSenderPins: [], hello: bogus, loopbackOnly: true)
        let l = MTLSListener(configuration: config, events: recorder.handler)
        XCTAssertEqual(MTLSListener.alpn, "sidecarchy-od/3")
        XCTAssertEqual(l.streamingHello.id, v.identities["receiver"]!.derivedID)
        XCTAssertEqual(l.streamingHello.pv, 3)
        let json = try XCTUnwrap(ControlMessage(payload: l.streamingHello.jsonData()))
        XCTAssertEqual(json.string("id"), v.identities["receiver"]!.derivedID)
        XCTAssertEqual(json.int("pv"), 3)
        XCTAssertNil(json.fields["cursorPort"])
    }

    // MARK: stop() invalidates in-flight accepts

    func testStopCancelsPendingHandshake() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let l = try XCTUnwrap(listener)
        // A TCP peer that never sends a ClientHello stays mid-handshake on the server.
        let c = TestClient(port: port, parameters: .tcp)
        client = c
        c.start()
        wait(for: [c.ready], timeout: 5)
        XCTAssertTrue(waitUntil { l.trackedConnectionCount == 1 }, "accepted connection must be tracked before .ready")
        l.stop()
        XCTAssertEqual(l.trackedConnectionCount, 0)
        wait(for: [c.terminal], timeout: 10)
        XCTAssertEqual(c.rawBytes.count, 0, "stopped listener must not send anything: \(Hex.encode(c.rawBytes))")
        XCTAssertTrue(recorder.accepted().isEmpty)
    }

    func testStopClosesActiveSession() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint])
        let l = try XCTUnwrap(listener)
        let c = connect(port: port, as: sender, alpn: [Wire.alpnStreaming])
        let hello = c.expectFrames(1)
        wait(for: [c.ready, hello], timeout: 10)
        XCTAssertEqual(l.trackedConnectionCount, 1)
        l.stop()
        XCTAssertEqual(l.trackedConnectionCount, 0)
        wait(for: [c.terminal], timeout: 10)
        XCTAssertEqual(c.frames.count, 1, "nothing after hello once stopped")
    }

    // MARK: Transport options (low-latency TCP_NODELAY)

    func testParametersEnableTCPNoDelay() throws {
        XCTAssertTrue(MTLSListener.tcpOptions().noDelay)

        let params = MTLSListener.parameters(tls: NWProtocolTLS.Options(), port: 9443, loopbackOnly: false)
        let tcp = try XCTUnwrap(params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        XCTAssertTrue(tcp.noDelay)
        XCTAssertFalse(params.allowLocalEndpointReuse)
        XCTAssertNil(params.requiredLocalEndpoint)

        let loopbackParams = MTLSListener.parameters(tls: NWProtocolTLS.Options(), port: 9443, loopbackOnly: true)
        let loopbackTCP = try XCTUnwrap(loopbackParams.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        XCTAssertTrue(loopbackTCP.noDelay)
        XCTAssertEqual(loopbackParams.requiredInterfaceType, .loopback)
        XCTAssertEqual(loopbackParams.requiredLocalEndpoint, .hostPort(host: .ipv4(.loopback), port: 9443))
        XCTAssertFalse(loopbackParams.allowLocalEndpointReuse)
    }

    // MARK: Pre-authentication limits (Rev 3: 4 pending handshakes, 5 s deadline)

    func testDefaultsMatchRev3Limits() {
        XCTAssertEqual(MTLSListener.defaultMaxPendingHandshakes, 4)
        XCTAssertEqual(MTLSListener.defaultHandshakeTimeout, 5)
    }

    func testFifthPendingHandshakeIsRejected() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint], handshakeTimeout: 60)
        let l = try XCTUnwrap(listener)
        // TCP peers that never send a ClientHello stay mid-handshake on the server.
        for _ in 0..<4 {
            let c = TestClient(port: port, parameters: .tcp)
            extraClients.append(c)
            c.start()
            wait(for: [c.ready], timeout: 5)
        }
        XCTAssertTrue(waitUntil { l.pendingHandshakeCount == 4 }, "pending \(l.pendingHandshakeCount)")
        let capped = recorder.expectation("cap enforced") {
            if case .rejected(_, .tooManyPendingHandshakes, _) = $0 { return true } else { return false }
        }
        let fifth = TestClient(port: port, parameters: .tcp)
        client = fifth
        fifth.start()
        wait(for: [capped, fifth.terminal], timeout: 10)
        XCTAssertEqual(l.pendingHandshakeCount, 4, "the 5th handshake must never be tracked")
        XCTAssertEqual(fifth.rawBytes.count, 0)
        XCTAssertTrue(extraClients.allSatisfy { $0.terminalReason == nil }, "the first four are not disturbed")
        XCTAssertTrue(recorder.accepted().isEmpty)
    }

    func testHandshakeDeadlineCancelsSilentPeer() throws {
        let port = try startListener(pins: [v.identities["sender"]!.fingerprint], handshakeTimeout: 0.5)
        let l = try XCTUnwrap(listener)
        let timedOut = recorder.expectation("handshake deadline") {
            if case .rejected(_, .handshakeTimeout, _) = $0 { return true } else { return false }
        }
        let c = TestClient(port: port, parameters: .tcp)
        client = c
        let started = Date()
        c.start()
        wait(for: [c.ready], timeout: 5)
        wait(for: [timedOut, c.terminal], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertEqual(l.pendingHandshakeCount, 0)
        XCTAssertEqual(c.rawBytes.count, 0)
        XCTAssertTrue(recorder.accepted().isEmpty)

        // A real sender completing in time is unaffected by the deadline.
        let accepted = recorder.expectation("accepted") { if case .accepted = $0 { return true } else { return false } }
        let good = TestClient(tlsPort: port, identity: sender, alpn: [Wire.alpnStreaming], serverPin: v.identities["receiver"]!.fingerprint)
        extraClients.append(good)
        good.start()
        let hello = good.expectFrames(1)
        wait(for: [accepted, hello], timeout: 10)
        _ = waitUntil(timeout: 0.8) { false }
        XCTAssertNil(good.terminalReason, "an authenticated session is no longer subject to the handshake deadline")
    }
}
