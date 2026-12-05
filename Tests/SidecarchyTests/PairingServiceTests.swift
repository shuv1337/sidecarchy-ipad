import Network
import XCTest
@testable import Sidecarchy

@MainActor
final class PairingServiceTests: XCTestCase {
    func testLivePairingCommitsOncePersistsAndEnablesEncryptedWiFi() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let app = fixture.app(streamingPort: 39443)
        defer { app.endPairing(); app.controller.stopAll() }
        app.start()
        app.setDisplayName("Studio iPad")
        XCTAssertFalse(app.wifiEnabled)
        let receiver = try XCTUnwrap(app.identity)
        app.submitPairingCode(fixture.code)
        let port = try readyPort(app.pairing)
        guard case .waitingForComputer(let advertisedPort, _, let name, let iPadPin, let senderPin, let remaining) = app.pairing.state else {
            return XCTFail("Expected pairing wait state")
        }
        XCTAssertEqual(advertisedPort, port)
        XCTAssertEqual(name, "Studio iPad")
        XCTAssertEqual(iPadPin, receiver.fingerprint.short)
        XCTAssertEqual(senderPin, fixture.senderVector.shortFP)
        XCTAssertTrue((1...120).contains(remaining))

        let client = try fixture.client(port: port, receiver: receiver)
        defer { client.cancel() }
        wait(for: [client.expectFrames(1)], timeout: 5)
        let frame = try XCTUnwrap(client.frames.first)
        let commit = try XCTUnwrap(ControlMessage(payload: frame))
        XCTAssertEqual(Set(commit.fields.keys), ["type", "tok", "receiver_id", "name", "stream_port"])
        XCTAssertEqual(commit.type, "pairCommit")
        XCTAssertEqual(commit.string("tok"), fixture.token)
        XCTAssertEqual(commit.string("receiver_id"), receiver.deviceID)
        XCTAssertEqual(commit.string("name"), "Studio iPad")
        XCTAssertEqual(commit.int("stream_port"), 39443)
        XCTAssertEqual(app.pairing.state, .awaitingConfirmation(iPadShortFingerprint: iPadPin, senderShortFingerprint: senderPin))
        XCTAssertTrue(try fixture.store.loadAll().isEmpty)

        // Once a candidate is selected, the socket is closed before a second TLS handshake.
        let extra = TestClient(port: port, parameters: .tcp)
        defer { extra.cancel() }
        extra.start()
        wait(for: [extra.terminal], timeout: 5)
        assertRejectedWithoutBytes(extra)
        XCTAssertEqual(client.rawBytes, try Framing.frame(frame, maxLength: Framing.pairingMax))
        XCTAssertNil(client.terminalReason)
        try fixture.ack(to: client, host: "  Studio\u{0000} Linux \n")
        wait(for: [client.terminal], timeout: 5)
        XCTAssertTrue(waitUntil { app.wifiListeningPort == 39443 })
        guard case .paired(let paired) = app.pairing.state else { return XCTFail("Expected paired state") }
        XCTAssertEqual(paired.displayName, "Studio Linux")
        XCTAssertEqual(paired.spkiSHA256, fixture.senderVector.fingerprint)
        XCTAssertEqual(try fixture.store.loadAll(), [paired])
        XCTAssertEqual(app.pairedSenders, [paired])
        XCTAssertFalse(app.pairing.isListening)
        XCTAssertNil(app.pairing.port)
        XCTAssertTrue(app.wifiEnabled)
        XCTAssertTrue(fixture.app().wifiEnabled, "the toggle persists")
        XCTAssertEqual(client.rawBytes, try Framing.frame(frame, maxLength: Framing.pairingMax))
        XCTAssertFalse(app.log.map(\.text).joined().contains(fixture.token))

        let stream = try fixture.client(port: 39443, receiver: receiver, alpn: Wire.alpnStreaming)
        defer { stream.cancel() }
        XCTAssertNotNil(stream.waitForFrame("hello"), "the streaming allowlist contains the newly paired sender")
    }

    func testConflictFailsBeforeCreatingListener() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let existing = PairedSender(senderID: fixture.senderVector.derivedID, spkiSHA256: fixture.rogueVector.fingerprint,
                                    displayName: "Other key", pairedAt: Date())
        try fixture.store.upsert(existing)
        let service = fixture.service()
        service.start(text: fixture.code, identity: try fixture.receiver(), name: "Sidecarchy", streamingPort: 9443)
        XCTAssertEqual(service.state, .failed(PairingService.pinConflictMessage))
        XCTAssertFalse(service.isListening)
        XCTAssertNil(service.port)
        XCTAssertEqual(try fixture.store.loadAll(), [existing])
    }

    func testWrongSPKIIsRejectedBeforeCommit() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let service = fixture.service()
        defer { service.cancel() }
        let receiver = try fixture.receiver()
        service.start(text: fixture.code, identity: receiver, name: "Sidecarchy", streamingPort: 9443)
        let client = try fixture.client(port: readyPort(service), receiver: receiver, rogue: true)
        defer { client.cancel() }
        wait(for: [client.terminal], timeout: 5)
        assertRejectedWithoutBytes(client)
        XCTAssertTrue(service.isListening, "a rejected handshake must not consume the ceremony")
        XCTAssertTrue(try fixture.store.loadAll().isEmpty)
    }

    func testStreamingALPNIsRejectedBeforeCommit() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let service = fixture.service()
        defer { service.cancel() }
        let receiver = try fixture.receiver()
        service.start(text: fixture.code, identity: receiver, name: "Sidecarchy", streamingPort: 9443)
        let client = try fixture.client(port: readyPort(service), receiver: receiver, alpn: Wire.alpnStreaming)
        defer { client.cancel() }
        wait(for: [client.terminal], timeout: 5)
        assertRejectedWithoutBytes(client)
        XCTAssertTrue(service.isListening)
        XCTAssertTrue(try fixture.store.loadAll().isEmpty)
    }

    func testMismatchedAckSenderIDIsRejectedWithoutPersisting() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let service = fixture.service()
        defer { service.cancel() }
        let receiver = try fixture.receiver()
        service.start(text: fixture.code, identity: receiver, name: "Sidecarchy", streamingPort: 9443)
        let client = try fixture.client(port: readyPort(service), receiver: receiver)
        defer { client.cancel() }
        XCTAssertNotNil(client.waitForFrame("pairCommit"))
        try fixture.ack(to: client, senderID: "different")
        wait(for: [client.terminal], timeout: 5)
        guard case .failed = service.state else { return XCTFail("Expected acknowledgment failure") }
        XCTAssertTrue(try fixture.store.loadAll().isEmpty)
        XCTAssertFalse(service.isListening)
    }

    func testOversizedAckIsRejectedWithoutPersisting() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let service = fixture.service()
        defer { service.cancel() }
        let receiver = try fixture.receiver()
        service.start(text: fixture.code, identity: receiver, name: "Sidecarchy", streamingPort: 9443)
        let client = try fixture.client(port: readyPort(service), receiver: receiver)
        defer { client.cancel() }
        XCTAssertNotNil(client.waitForFrame("pairCommit"))
        try fixture.ack(to: client, host: String(repeating: "a", count: Framing.pairingMax))
        wait(for: [client.terminal], timeout: 5)
        guard case .failed = service.state else { return XCTFail("Expected oversized acknowledgment failure") }
        XCTAssertFalse(service.isListening)
        XCTAssertTrue(try fixture.store.loadAll().isEmpty)
    }

    func testCancelClosesSelectedPeerAndListener() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let service = fixture.service()
        let receiver = try fixture.receiver()
        service.start(text: fixture.code, identity: receiver, name: "Sidecarchy", streamingPort: 9443)
        let client = try fixture.client(port: readyPort(service), receiver: receiver)
        defer { client.cancel() }
        XCTAssertNotNil(client.waitForFrame("pairCommit"))
        service.cancel()
        wait(for: [client.terminal], timeout: 5)
        XCTAssertEqual(service.state, .scanning)
        XCTAssertFalse(service.isListening)
        XCTAssertNil(service.port)
        XCTAssertTrue(try fixture.store.loadAll().isEmpty)
    }

    func testTimeoutClosesListenerAndPeerAwaitingUserConfirmation() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let service = fixture.service(timeout: 2)
        defer { service.cancel() }
        let receiver = try fixture.receiver()
        service.start(text: fixture.code, identity: receiver, name: "Sidecarchy", streamingPort: 9443)
        let client = try fixture.client(port: readyPort(service), receiver: receiver)
        defer { client.cancel() }
        XCTAssertNotNil(client.waitForFrame("pairCommit"))
        wait(for: [client.terminal], timeout: 5)
        guard case .failed(let message) = service.state else { return XCTFail("Expected timeout") }
        XCTAssertTrue(message.contains("expired"))
        XCTAssertFalse(service.isListening)
        XCTAssertNil(service.port)
        XCTAssertTrue(try fixture.store.loadAll().isEmpty)
    }

    func testHandshakeLimitRejectsFifthSocketAndExpiresSilentOnes() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let service = fixture.service()
        defer { service.cancel() }
        let receiver = try fixture.receiver()
        service.start(text: fixture.code, identity: receiver, name: "Sidecarchy", streamingPort: 9443)
        let port = try readyPort(service)
        let silent = (1...4).map { _ in TestClient(port: port, parameters: .tcp) }
        defer { silent.forEach { $0.cancel() } }
        silent.forEach { $0.start() }
        XCTAssertTrue(waitUntil { service.pendingHandshakeCount == 4 })

        let extra = TestClient(port: port, parameters: .tcp)
        defer { extra.cancel() }
        extra.start()
        wait(for: [extra.terminal], timeout: 2)
        assertRejectedWithoutBytes(extra)
        XCTAssertEqual(service.pendingHandshakeCount, 4)

        wait(for: silent.map(\.terminal), timeout: 7)
        silent.forEach { assertRejectedWithoutBytes($0) }
        XCTAssertEqual(service.pendingHandshakeCount, 0)
        let valid = try fixture.client(port: port, receiver: receiver)
        defer { valid.cancel() }
        XCTAssertNotNil(valid.waitForFrame("pairCommit"))
    }

    func testBonjourPairingTXTOnlyContainsVersionAndDerivedTag() throws {
        let fixture = try PairingFixture()
        let uri = try XCTUnwrap(PairingURI(fixture.code))
        let service = PairingService.service(name: "Studio iPad", tag: uri.pairTag)
        XCTAssertEqual(service.name, "Studio iPad")
        XCTAssertEqual(service.type, "_sidecarchy-pair._tcp")
        XCTAssertEqual(service.txtRecordObject?.dictionary, ["v": "1", "pair": fixture.pairTag])
    }

    private func readyPort(_ service: PairingService) throws -> UInt16 {
        XCTAssertTrue(waitUntil {
            if case .waitingForComputer = service.state { return true }
            return false
        })
        return try XCTUnwrap(service.port)
    }
}

/// Real, isolated Keychain services and identities shared by the pairing and app integration tests.
@MainActor
struct PairingFixture {
    let serviceName = "dev.shuv.sidecarchy.tests.pairing.\(UUID())"
    let senderVector: VectorIdentity
    let rogueVector: VectorIdentity
    let token: String
    let pairTag: String
    var store: PairedSendersStore { PairedSendersStore(service: serviceName) }
    var defaults: UserDefaults { UserDefaults(suiteName: serviceName)! }
    var code: String {
        "sidecarchy://pair?v=1&sid=\(senderVector.derivedID)&sfp=\(senderVector.spkiSHA256B64URL)&tok=\(token)"
    }

    init() throws {
        let v = try Vectors.load()
        senderVector = try XCTUnwrap(v.identities["sender"])
        rogueVector = try XCTUnwrap(v.identities["rogue"])
        let vector = try XCTUnwrap(v.pairingTags.first)
        token = vector.tokB64URL
        pairTag = vector.tag
    }

    func receiver() throws -> DeviceIdentity {
        try IdentityStore(tag: "\(serviceName).receiver").loadOrCreate(preferSecureEnclave: false)
    }

    func service(timeout: TimeInterval = 120) -> PairingService {
        PairingService(store: store, configuration: .init(timeout: timeout, loopbackOnly: true))
    }

    func app(streamingPort: UInt16 = 0, pairedStore: PairedSendersStore? = nil) -> AppModel {
        var config = DisplaySessionController.Configuration()
        config.usbPort = .any
        config.wifiPort = NWEndpoint.Port(rawValue: streamingPort)!
        config.wifiLoopbackOnly = true
        config.watchdogTimeout = nil
        return AppModel(defaults: defaults, identityStore: IdentityStore(tag: "\(serviceName).receiver"),
                        pairedStore: pairedStore ?? store, configuration: config, pairingConfiguration: .init(loopbackOnly: true))
    }

    func client(port: UInt16, receiver: DeviceIdentity, alpn: String = Wire.alpnPairing, rogue: Bool = false) throws -> TestClient {
        let vector = rogue ? rogueVector : senderVector
        let tag = "\(serviceName).\(rogue ? "rogue" : "sender")"
        let identity = try vector.importIdentity(tag: tag)
        let client = TestClient(tlsPort: port, identity: identity, alpn: [alpn], serverPin: receiver.fingerprint)
        client.start()
        return client
    }

    func ack(to client: TestClient, host: String = "Linux", senderID: String? = nil) throws {
        try client.send(JSONSerialization.data(withJSONObject: [
            "type": "pairAck", "status": "ok", "sender_id": senderID ?? senderVector.derivedID, "host_name": host,
        ]))
    }

    func cleanUp() {
        for tag in ["receiver", "sender", "rogue"] { IdentityStore.deleteImported(tag: "\(serviceName).\(tag)") }
        for sender in (try? store.loadAll()) ?? [] { _ = try? store.remove(senderID: sender.senderID) }
        defaults.removePersistentDomain(forName: serviceName)
    }
}
