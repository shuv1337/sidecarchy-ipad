import Network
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
        app.setDisplayName("  Studio\u{0000} iPad\n")
        XCTAssertEqual(app.displayName, "Studio iPad")
        XCTAssertEqual(fixture.app().displayName, "Studio iPad")
        app.setDisplayName(String(repeating: "é", count: 64))
        XCTAssertEqual(app.displayName, String(repeating: "é", count: 31))
        app.setDisplayName("\t\n")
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
        XCTAssertTrue(fixture.store.list().isEmpty)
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
        XCTAssertEqual(fixture.store.list().count, 1)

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

    private func seedSender(_ fixture: PairingFixture) throws -> PairedSender {
        let sender = PairedSender(senderID: fixture.senderVector.derivedID, spkiSHA256: fixture.senderVector.fingerprint,
                                  displayName: "Linux", pairedAt: Date())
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
