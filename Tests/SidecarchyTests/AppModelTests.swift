import Network
import Security
import XCTest
@testable import Sidecarchy

@MainActor
final class AppModelTests: XCTestCase {
    func testFreshSettingsStartUSBOnly() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let app = fixture.app()
        defer { app.controller.stopAll() }
        app.start()
        XCTAssertTrue(waitUntil { app.usbReady })
        XCTAssertFalse(app.wifiEnabled)
        XCTAssertFalse(app.controller.isWiFiListening)
        XCTAssertTrue(app.controller.snapshot.usbEnabled)
        XCTAssertEqual(app.displayName, "Sidecarchy")
        XCTAssertTrue(app.pairedSenders.isEmpty)
    }

    func testStreamingBonjourTXTOnlyAdvertisesWireVersionTLSAndDerivedID() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let id = try fixture.receiver().deviceID
        let service = MTLSListener.service(name: "Studio iPad", receiverID: id)
        XCTAssertEqual(service.name, "Studio iPad")
        XCTAssertEqual(service.type, "_sidecarchy._tcp")
        XCTAssertEqual(service.txtRecordObject?.dictionary, ["v": "1", "pv": "3", "tls": "1", "id": id])
    }

    func testDisplayNameIsSanitizedAndPersists() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let app = fixture.app()
        app.setDisplayName("  Studio\u{0000}\u{FFFD} iPad\n")
        XCTAssertEqual(app.displayName, "Studio iPad")
        XCTAssertEqual(fixture.app().displayName, "Studio iPad")
        app.setDisplayName(String(repeating: "é", count: 64))
        XCTAssertEqual(app.displayName, String(repeating: "é", count: 31))
        app.setDisplayName("\t\u{FFFD}\n")
        XCTAssertEqual(app.displayName, "Sidecarchy")
    }

    func testUnpairSendsClosingAndRejectsRevokedPinWhileUSBRemainsAvailable() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let sender = try seedSender(fixture)
        let app = fixture.app()
        defer { app.controller.stopAll() }
        app.start()
        app.setWiFiEnabled(true)
        let (wifi, port) = try connectWiFi(app, fixture)
        defer { wifi.cancel() }
        app.unpair(sender)
        XCTAssertTrue(app.pairedSenders.isEmpty)
        XCTAssertTrue(try fixture.store.loadAll().isEmpty)
        XCTAssertTrue(app.wifiEnabled)
        XCTAssertEqual(app.controller.wifiPort, port, "unpair updates live pins without restarting the listener")
        XCTAssertNotNil(wifi.waitForFrame("closing"))
        wait(for: [wifi.terminal], timeout: 5)

        let revoked = try fixture.client(port: port, receiver: XCTUnwrap(app.identity), alpn: Wire.alpnStreaming)
        defer { revoked.cancel() }
        wait(for: [revoked.terminal], timeout: 5)
        assertRejectedWithoutBytes(revoked)

        let usb = try connectUSB(app)
        defer { usb.cancel() }
        XCTAssertEqual(app.snapshot.transport, .usb)
    }

    func testSwitchingOffSendsClosingStopsWiFiAndPersistsWithoutDroppingUSB() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        _ = try seedSender(fixture)
        let app = fixture.app()
        defer { app.controller.stopAll() }
        app.start()
        app.setWiFiEnabled(true)
        let (wifi, _) = try connectWiFi(app, fixture)
        defer { wifi.cancel() }
        app.setWiFiEnabled(false)
        XCTAssertFalse(app.controller.isWiFiListening)
        XCTAssertNil(app.controller.wifiPort)
        XCTAssertNotNil(wifi.waitForFrame("closing"))
        wait(for: [wifi.terminal], timeout: 5)
        XCTAssertFalse(fixture.app().wifiEnabled)
        XCTAssertEqual(try fixture.store.loadAll().count, 1)

        let usb = try connectUSB(app)
        defer { usb.cancel() }
        app.setWiFiEnabled(true)
        app.setWiFiEnabled(false)
        XCTAssertEqual(app.controller.snapshot.transport, .usb)
        XCTAssertEqual(app.controller.snapshot.phase, .streaming)
        XCTAssertNil(usb.terminalReason)
    }

    func testUnpairAndAllowlistChangesLeaveActiveUSBSessionUntouched() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let sender = try seedSender(fixture)
        let app = fixture.app()
        defer { app.controller.stopAll() }
        app.start()
        app.setWiFiEnabled(true)
        let usb = try connectUSB(app)
        defer { usb.cancel() }
        app.unpair(sender)
        XCTAssertTrue(app.controller.isWiFiListening)
        XCTAssertTrue(app.controller.isUSBListening)
        XCTAssertEqual(app.controller.snapshot.phase, .streaming)
        XCTAssertEqual(app.controller.snapshot.transport, .usb)
        XCTAssertTrue(usb.frames(ofType: "closing").isEmpty)
        XCTAssertNil(usb.terminalReason)
    }

    func testLoadIdentityReloadsPairedSendersAndPreservesLivePinsOnReadFailure() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let sender = try seedSender(fixture)
        let reads = PairedSenderReads()
        reads.failLoadAll = true
        fixture.defaults.set(true, forKey: "encryptedWiFiEnabled")
        let app = fixture.app(pairedStore: PairedSendersStore(service: fixture.serviceName, copyMatching: reads.copyMatching))
        defer { app.controller.stopAll() }
        app.start()
        XCTAssertFalse(app.controller.isWiFiListening)
        XCTAssertTrue(app.pairedSendersUnavailable)
        XCTAssertTrue(waitUntil { app.usbReady })

        reads.failLoadAll = false
        app.loadIdentity()
        XCTAssertFalse(app.pairedSendersUnavailable)
        XCTAssertEqual(app.pairedSenders, [sender])
        XCTAssertTrue(waitUntil { app.wifiListeningPort != nil })
        let port = try XCTUnwrap(app.wifiListeningPort)

        let other = try seedSender(fixture, rogue: true)
        app.loadIdentity()
        XCTAssertEqual(Set(app.pairedSenders.map(\.senderID)), Set([sender.senderID, other.senderID]))
        reads.failLoadAll = true
        app.loadIdentity()
        XCTAssertTrue(app.pairedSendersUnavailable)
        XCTAssertEqual(Set(app.pairedSenders.map(\.senderID)), Set([sender.senderID, other.senderID]))
        XCTAssertEqual(app.controller.wifiPort, port)
        let wifi = try fixture.client(port: port, receiver: XCTUnwrap(app.identity), alpn: Wire.alpnStreaming, rogue: true)
        defer { wifi.cancel() }
        XCTAssertNotNil(wifi.waitForFrame("hello"), "A new connection must still be authorized by the refreshed live pins")
    }

    func testPairAndUnpairApplyCommittedChangesWhenKeychainReloadFails() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let other = try seedSender(fixture, rogue: true)
        let reads = PairedSenderReads()
        let app = fixture.app(streamingPort: 39444,
                              pairedStore: PairedSendersStore(service: fixture.serviceName, copyMatching: reads.copyMatching))
        defer { app.endPairing(); app.controller.stopAll() }
        app.start()
        app.setWiFiEnabled(true)
        app.submitPairingCode(fixture.code)
        XCTAssertTrue(waitUntil {
            if case .waitingForComputer = app.pairing.state { return true }
            return false
        })
        let pairingClient = try fixture.client(port: XCTUnwrap(app.pairing.port), receiver: XCTUnwrap(app.identity))
        defer { pairingClient.cancel() }
        _ = try XCTUnwrap(pairingClient.waitForFrame("pairCommit"))
        reads.failLoadAll = true
        try fixture.ack(to: pairingClient)
        wait(for: [pairingClient.terminal], timeout: 5)
        guard case .paired(let sender) = app.pairing.state else { return XCTFail("Expected pairing to succeed") }
        XCTAssertEqual(app.pairedSenders, [sender, other])
        XCTAssertTrue(app.pairedSendersUnavailable)

        let (wifi, port) = try connectWiFi(app, fixture)
        defer { wifi.cancel() }
        app.unpair(sender)
        XCTAssertEqual(app.pairedSenders, [other])
        XCTAssertEqual(try fixture.store.loadAll(), [other])
        XCTAssertNil(app.errorMessage)
        XCTAssertNotNil(wifi.waitForFrame("closing"))
        wait(for: [wifi.terminal], timeout: 5)

        let receiver = try XCTUnwrap(app.identity)
        let revoked = try fixture.client(port: port, receiver: receiver, alpn: Wire.alpnStreaming)
        defer { revoked.cancel() }
        wait(for: [revoked.terminal], timeout: 5)
        assertRejectedWithoutBytes(revoked)
        let remaining = try fixture.client(port: port, receiver: receiver, alpn: Wire.alpnStreaming, rogue: true)
        defer { remaining.cancel() }
        XCTAssertNotNil(remaining.waitForFrame("hello"))
    }

    func testStreamingEndsPairingBeforeNotifyingTheViewController() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let app = fixture.app(streamingPort: 9443)
        defer { app.endPairing(); app.controller.stopAll() }
        app.start()
        app.openPairing()
        app.submitPairingCode(fixture.code)
        XCTAssertTrue(app.isPairingPresented)
        XCTAssertTrue(app.pairing.isListening)

        let notified = expectation(description: "Streaming phase callback")
        app.onPhaseChange = { [weak app] phase in
            guard phase == .streaming else { return }
            XCTAssertEqual(app?.isPairingPresented, false)
            XCTAssertEqual(app?.pairing.isListening, false)
            XCTAssertEqual(app?.pairing.state, .scanning)
            notified.fulfill()
        }
        let usb = try connectUSB(app)
        defer { usb.cancel() }
        wait(for: [notified], timeout: 5)
    }

    func testSceneDidEnterBackgroundEndsActivePairing() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let app = fixture.app(streamingPort: 9443)
        defer { app.endPairing(); app.controller.stopAll() }
        app.start()
        app.openPairing()
        app.submitPairingCode(fixture.code)
        XCTAssertTrue(app.isPairingPresented)
        XCTAssertTrue(app.pairing.isListening)

        let flushed = expectation(description: "Background flush")
        app.sceneDidEnterBackground { flushed.fulfill() }
        XCTAssertFalse(app.isPairingPresented)
        XCTAssertFalse(app.pairing.isListening)
        XCTAssertEqual(app.pairing.state, .scanning)
        wait(for: [flushed], timeout: 5)
    }

    func testDiagnosticsDoNotEchoPairingURIsTokensOrUnexpectedControlFields() throws {
        let fixture = try PairingFixture()
        defer { fixture.cleanUp() }
        let app = fixture.app()
        defer { app.endPairing(); app.controller.stopAll() }
        app.start()
        app.submitPairingCode(fixture.code + "&bad=1")
        guard case .failed = app.pairing.state else { return XCTFail("Expected invalid code failure") }
        let usb = try connectUSB(app)
        defer { usb.cancel() }
        for type in ["ping", "updateRequired", fixture.code] {
            try usb.send(JSONSerialization.data(withJSONObject: [
                "type": type, "message": fixture.code, "tok": fixture.token, "qr_uri": fixture.code,
            ]))
        }
        XCTAssertTrue(waitUntil { app.log.contains { $0.text.contains("← unknown") } })
        let log = app.log.map(\.text).joined(separator: "\n")
        for secret in ["tok", "qr_uri", fixture.token, fixture.code] {
            XCTAssertFalse(log.contains(secret))
        }
    }

    private func seedSender(_ fixture: PairingFixture, rogue: Bool = false) throws -> PairedSender {
        let vector = rogue ? fixture.rogueVector : fixture.senderVector
        let sender = PairedSender(senderID: vector.derivedID, spkiSHA256: vector.fingerprint,
                                  displayName: "Linux", pairedAt: Date(timeIntervalSince1970: 1_750_000_000))
        try fixture.store.upsert(sender)
        return sender
    }

    private func connectWiFi(_ app: AppModel, _ fixture: PairingFixture) throws -> (TestClient, UInt16) {
        XCTAssertTrue(waitUntil { app.wifiListeningPort != nil })
        let port = try XCTUnwrap(app.wifiListeningPort)
        let client = try fixture.client(port: port, receiver: XCTUnwrap(app.identity), alpn: Wire.alpnStreaming)
        try startStreaming(client, app: app, transport: .wifi)
        return (client, port)
    }

    private func connectUSB(_ app: AppModel) throws -> TestClient {
        XCTAssertTrue(waitUntil { app.usbReady })
        let client = TestClient(port: try XCTUnwrap(app.controller.usbPort), parameters: .tcp)
        client.start()
        try startStreaming(client, app: app, transport: .usb)
        return client
    }

    private func startStreaming(_ client: TestClient, app: AppModel, transport: TransportKind) throws {
        XCTAssertNotNil(client.waitForFrame("hello"))
        try client.send(Data(#"{"type":"welcome","pv":3,"min":1,"codec":"h264"}"#.utf8))
        XCTAssertTrue(waitUntil { app.snapshot.phase == .streaming && app.snapshot.transport == transport })
    }
}

private final class PairedSenderReads: @unchecked Sendable {
    private let lock = NSLock()
    private var shouldFail = false

    var failLoadAll: Bool {
        get { lock.withLock { shouldFail } }
        set { lock.withLock { shouldFail = newValue } }
    }

    func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        let limit = (query as NSDictionary)[kSecMatchLimit] as? String
        if failLoadAll, limit == kSecMatchLimitAll as String { return errSecInteractionNotAllowed }
        return SecItemCopyMatching(query, result)
    }
}
