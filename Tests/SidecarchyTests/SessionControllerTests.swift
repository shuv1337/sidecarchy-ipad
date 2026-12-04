import Network
import XCTest
@testable import Sidecarchy

/// Live loopback tests of `DisplaySessionController`: real listeners, real TLS 1.3 mTLS, real
/// H.264 decode.
final class SessionControllerTests: XCTestCase {
    private let geometry = DisplayGeometry(pixelsWide: 2732, pixelsHigh: 2048, scale: 2)
    private var controllers: [DisplaySessionController] = []
    private var clients: [TestClient] = []
    private var extraListeners: [USBLoopbackListener] = []
    private var recorder: EventRecorder!
    private var v: Vectors!

    override func setUpWithError() throws {
        recorder = EventRecorder()
        v = try Vectors.load()
    }

    override func tearDown() {
        clients.forEach { $0.cancel() }
        controllers.forEach { $0.stopAll() }
        extraListeners.forEach { $0.stop() }
        for tag in ["receiver", "sender", "rogue"] {
            IdentityStore.deleteImported(tag: "dev.shuv.sidecarchy.tests.session.\(tag)")
        }
    }

    private func makeController(usbPort: NWEndpoint.Port = .any, watchdog: TimeInterval? = nil) -> DisplaySessionController {
        var config = DisplaySessionController.Configuration()
        config.usbPort = usbPort
        config.wifiPort = .any
        config.wifiLoopbackOnly = true
        config.watchdogTimeout = watchdog
        let c = DisplaySessionController(configuration: config, geometry: geometry, events: recorder.handler)
        controllers.append(c)
        return c
    }

    private func startUSB(_ c: DisplaySessionController) throws -> UInt16 {
        let ready = recorder.expectation("usb ready") {
            if case .listenerReady(USBLoopbackListener.name, _) = $0 { return true } else { return false }
        }
        try c.startUSB(receiverID: v.identities["receiver"]!.derivedID)
        wait(for: [ready], timeout: 5)
        return try XCTUnwrap(c.usbPort)
    }

    private func connectUSB(_ port: UInt16) -> TestClient {
        let client = TestClient(port: port, parameters: .tcp)
        clients.append(client)
        client.start()
        return client
    }

    /// Connects, receives `hello`, sends `welcome`, waits for `.streaming`.
    private func welcomedUSBClient(_ c: DisplaySessionController, port: UInt16) throws -> TestClient {
        let client = connectUSB(port)
        XCTAssertNotNil(client.waitForFrame("hello"), "no hello")
        try client.send(Data(#"{"type":"welcome","pv":3,"min":1,"codec":"h264"}"#.utf8))
        XCTAssertTrue(waitUntil { c.snapshot.phase == .streaming }, "phase \(c.snapshot.phase)")
        return client
    }

    // MARK: USB loopback end-to-end

    func testUSBLoopbackHelloWelcomeVideoAndInputEndToEnd() throws {
        let stream = try H264TestStream.make(width: 320, height: 240, frameCount: 5)
        let c = makeController()
        let port = try startUSB(c)
        XCTAssertTrue(c.isUSBListening)

        let client = connectUSB(port)
        let hello = try XCTUnwrap(client.waitForFrame("hello"))
        XCTAssertEqual(hello.int("pixelsWide"), 2732)
        XCTAssertEqual(hello.int("pixelsHigh"), 2048)
        XCTAssertEqual(hello.double("scale"), 2)
        XCTAssertEqual(hello.string("device"), "iPad")
        XCTAssertEqual(hello.string("id"), v.identities["receiver"]!.derivedID)
        XCTAssertEqual(hello.int("pv"), 3)
        XCTAssertEqual(hello.string("app"), "sidecarchy-ipad")
        XCTAssertEqual(hello.fields["codecs"] as? [String], ["h264"])
        XCTAssertEqual(hello.int("maxFps"), 60)
        XCTAssertNil(hello.fields["cursorPort"])
        XCTAssertTrue(waitUntil { c.snapshot.phase == .handshaking })
        XCTAssertEqual(c.snapshot.transport, .usb)

        try client.send(Data(#"{"type":"welcome","pv":3,"min":1,"codec":"h264"}"#.utf8))
        XCTAssertTrue(waitUntil { c.snapshot.phase == .streaming })
        XCTAssertNotNil(client.waitForFrame("ping"), "receiver pings after welcome")

        // A P-frame before any IDR asks the sender for a keyframe.
        try client.send(stream.payload(1))
        XCTAssertNotNil(client.waitForFrame("kf"), "decoder must request a keyframe")

        // Real H.264 (with telemetry prefix) decodes into the mailbox.
        for i in stream.units.indices { try client.send(stream.payload(i)) }
        XCTAssertTrue(waitUntil { c.decoder.stats.decoded == 5 }, "decoded \(c.decoder.stats)")
        let frame = try XCTUnwrap(c.mailbox.take())
        XCTAssertEqual(frame.width, 320)
        XCTAssertEqual(frame.height, 240)
        XCTAssertTrue(waitUntil { c.snapshot.videoWidth == 320 })

        // Input travels back on the same session.
        c.send(.touch(phase: .began, x: 0.5, y: 0.25, t: 1))
        c.send(.scroll(dx: 3, dy: -4))
        c.send(.pencil(.init(phase: .down, x: 0.1, y: 0.2, pressure: 0.5, azimuth: 0, altitude: 1.2, rotation: nil, t: 2)))
        c.send(.proximity(entering: true, x: 0.1, y: 0.2))
        let touch = try XCTUnwrap(client.waitForFrame("touch"))
        XCTAssertEqual(touch.string("phase"), "began")
        XCTAssertEqual(touch.double("x"), 0.5)
        XCTAssertEqual(touch.double("y"), 0.25)
        XCTAssertEqual(client.waitForFrame("scroll")?.double("dy"), -4)
        XCTAssertEqual(client.waitForFrame("pencil")?.double("pressure"), 0.5)
        XCTAssertEqual(client.waitForFrame("proximity")?.fields["entering"] as? Bool, true)

        // 1 Hz stats and RTT from pong.
        let stats = try XCTUnwrap(client.waitForFrame("stats", timeout: 3))
        XCTAssertNotNil(stats.double("fps"))
        let ping = try XCTUnwrap(client.frames(ofType: "ping").last?.double("t"))
        try client.send(Data(#"{"type":"pong","t":\#(ping),"mt":1.0}"#.utf8))
        XCTAssertTrue(waitUntil { c.snapshot.rttMilliseconds != nil })
        // Sender health pings are accepted and ignored for policy.
        try client.send(Data(#"{"type":"ping","drops":0,"capFps":60,"future":"field"}"#.utf8))
        XCTAssertEqual(c.snapshot.phase, .streaming)
    }

    func testInputIsNotSentBeforeWelcome() throws {
        let c = makeController()
        let port = try startUSB(c)
        let client = connectUSB(port)
        XCTAssertNotNil(client.waitForFrame("hello"))
        c.send(.touch(phase: .began, x: 0, y: 0, t: nil))
        _ = waitUntil(timeout: 0.3) { false }
        XCTAssertTrue(client.frames(ofType: "touch").isEmpty)
    }

    func testUserDisconnectSendsClosing() throws {
        let c = makeController()
        let port = try startUSB(c)
        let client = try welcomedUSBClient(c, port: port)
        c.disconnect()
        XCTAssertNotNil(client.waitForFrame("closing"))
        wait(for: [client.terminal], timeout: 5)
        XCTAssertTrue(waitUntil { c.snapshot.phase == .idle })
        XCTAssertTrue(c.isUSBListening, "disconnect ends the session, not the listener")
    }

    // MARK: Resize debounce

    func testResizeIsDebouncedTo300msAndResendsHello() throws {
        let c = makeController()
        let port = try startUSB(c)
        let client = try welcomedUSBClient(c, port: port)
        XCTAssertEqual(client.frames(ofType: "hello").count, 1)

        c.updateGeometry(DisplayGeometry(pixelsWide: 2048, pixelsHigh: 2732, scale: 2))
        c.updateGeometry(DisplayGeometry(pixelsWide: 1500, pixelsHigh: 2000, scale: 2))
        c.updateGeometry(DisplayGeometry(pixelsWide: 1366, pixelsHigh: 1024, scale: 2))
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertEqual(client.frames(ofType: "hello").count, 1, "no hello before the 300 ms debounce elapses")

        let second = try XCTUnwrap(client.waitForFrame("hello", atLeast: 2, timeout: 2))
        XCTAssertEqual(second.int("pixelsWide"), 1366, "only the last geometry is sent")
        XCTAssertEqual(second.int("pixelsHigh"), 1024)
        XCTAssertEqual(second.string("id"), v.identities["receiver"]!.derivedID)
        XCTAssertEqual(second.int("pv"), 3)
        XCTAssertEqual(second.int("maxFps"), 60)
        _ = waitUntil(timeout: 0.5) { false }
        XCTAssertEqual(client.frames(ofType: "hello").count, 2, "exactly one re-hello per settled resize")

        // An unchanged geometry does not re-send.
        c.updateGeometry(DisplayGeometry(pixelsWide: 1366, pixelsHigh: 1024, scale: 2))
        _ = waitUntil(timeout: 0.5) { false }
        XCTAssertEqual(client.frames(ofType: "hello").count, 2)
    }

    func testIdleGeometryAppliesImmediatelyToNextHello() throws {
        let c = makeController()
        c.updateGeometry(DisplayGeometry(pixelsWide: 1024, pixelsHigh: 768, scale: 1))
        XCTAssertEqual(c.currentGeometry.pixelsWide, 1024)
        let port = try startUSB(c)
        let client = connectUSB(port)
        XCTAssertEqual(client.waitForFrame("hello")?.int("pixelsWide"), 1024)
    }

    // MARK: Lifecycle

    func testDidEnterBackgroundSendsSleepingButWillResignActiveDoesNot() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 2)
        let c = makeController()
        let port = try startUSB(c)
        let client = try welcomedUSBClient(c, port: port)

        // Control Center / Notification Center / Stage Manager focus change.
        c.sceneWillResignActive()
        _ = waitUntil(timeout: 0.5) { false }
        XCTAssertTrue(client.frames(ofType: "sleeping").isEmpty, "willResignActive must not send sleeping")
        XCTAssertEqual(c.snapshot.phase, .streaming, "willResignActive must not tear down the display")
        c.sceneDidBecomeActive()
        try client.send(stream.payload(0))
        XCTAssertTrue(waitUntil { c.decoder.stats.decoded == 1 })

        // Real backgrounding.
        let flushed = expectation(description: "background flush completed")
        c.sceneDidEnterBackground { flushed.fulfill() }
        XCTAssertNotNil(client.waitForFrame("sleeping"))
        wait(for: [flushed, client.terminal], timeout: 5)
        XCTAssertTrue(waitUntil { c.snapshot.phase == .idle })

        // Returning: listener is still alive (nothing to restart) and the decoder was reset.
        c.sceneDidBecomeActive()
        XCTAssertTrue(waitUntil { c.decoder.isAwaitingKeyframe })
        XCTAssertTrue(c.isUSBListening)
        let again = try welcomedUSBClient(c, port: port)
        XCTAssertEqual(again.frames(ofType: "hello").count, 1)
    }

    func testDidEnterBackgroundWhileIdleFlushesImmediately() {
        let c = makeController()
        let flushed = expectation(description: "flushed")
        c.sceneDidEnterBackground { flushed.fulfill() }
        wait(for: [flushed], timeout: 2)
    }

    func testDidBecomeActiveRecreatesFailedListener() throws {
        // Occupy a loopback port so the controller's USB listener fails closed.
        let occupierEvents = EventRecorder()
        let occupier = USBLoopbackListener(port: .any, hello: HelloMessage(pixelsWide: 1, pixelsHigh: 1, scale: 1), events: occupierEvents.handler)
        extraListeners.append(occupier)
        try occupier.start()
        XCTAssertTrue(waitUntil { occupier.port != nil && occupier.port != 0 })
        let busyPort = try XCTUnwrap(occupier.port)

        let c = makeController(usbPort: NWEndpoint.Port(rawValue: busyPort)!)
        let failed = recorder.expectation("usb failed closed") {
            if case .listenerFailed(USBLoopbackListener.name, _) = $0 { return true } else { return false }
        }
        try c.startUSB(receiverID: nil)
        wait(for: [failed], timeout: 5)
        XCTAssertTrue(waitUntil { !c.isUSBListening })

        // Wait until the occupying socket is really released before the scene becomes active.
        let released = occupierEvents.expectation("occupier released") {
            if case .listenerStopped = $0 { return true } else { return false }
        }
        occupier.stop()
        wait(for: [released], timeout: 5)
        let ready = recorder.expectation("usb ready after recovery") {
            if case .listenerReady(USBLoopbackListener.name, busyPort) = $0 { return true } else { return false }
        }
        c.sceneDidBecomeActive()
        wait(for: [ready], timeout: 5)
        XCTAssertTrue(c.isUSBListening)
        XCTAssertEqual(c.usbPort, busyPort)
    }

    // MARK: Multi-host policy over real TLS 1.3 mTLS

    private func importIdentity(_ name: String) throws -> DeviceIdentity {
        try v.identities[name]!.importIdentity(tag: "dev.shuv.sidecarchy.tests.session.\(name)")
    }

    private func tlsClient(_ port: UInt16, as identity: DeviceIdentity) -> TestClient {
        let client = TestClient(tlsPort: port, identity: identity, alpn: [Wire.alpnStreaming], serverPin: v.identities["receiver"]!.fingerprint)
        clients.append(client)
        client.start()
        return client
    }

    func testSecondPairedHostGetsBusyAndSameHostReconnectReplaces() throws {
        let receiver = try importIdentity("receiver")
        let hostA = try importIdentity("sender")
        let hostB = try importIdentity("rogue")
        let c = makeController()
        let ready = recorder.expectation("wifi ready") {
            if case .listenerReady(MTLSListener.name, _) = $0 { return true } else { return false }
        }
        // Both hosts are paired (pinned).
        try c.startWiFi(identity: receiver, authorizedSenderPins: [v.identities["sender"]!.fingerprint, v.identities["rogue"]!.fingerprint])
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(c.wifiPort)

        // Host A streams.
        let a = tlsClient(port, as: hostA)
        let helloA = try XCTUnwrap(a.waitForFrame("hello"))
        XCTAssertEqual(helloA.string("id"), v.identities["receiver"]!.derivedID)
        XCTAssertEqual(helloA.int("pv"), 3)
        XCTAssertEqual(helloA.int("maxFps"), 60)
        XCTAssertNil(helloA.fields["cursorPort"])
        try a.send(Data(#"{"type":"welcome","pv":3,"min":1}"#.utf8))
        XCTAssertTrue(waitUntil { c.snapshot.phase == .streaming })
        XCTAssertEqual(c.snapshot.transport, .wifi)
        XCTAssertEqual(c.snapshot.tlsVersion, "TLS 1.3")
        XCTAssertEqual(c.snapshot.peerFingerprint, v.identities["sender"]!.shortFP)

        // Host B completes mTLS, gets exactly `busy`, and is closed.
        let b = tlsClient(port, as: hostB)
        wait(for: [b.ready], timeout: 10)
        let busy = try XCTUnwrap(b.waitForFrame("busy"))
        XCTAssertEqual(busy.string("activeHost"), v.identities["sender"]!.shortFP)
        wait(for: [b.terminal], timeout: 5)
        XCTAssertEqual(b.frames.count, 1, "busy host receives no hello: \(b.frames.compactMap { controlType($0) })")
        XCTAssertNil(b.framingError)

        // Host A is undisturbed.
        XCTAssertEqual(c.snapshot.phase, .streaming)
        XCTAssertEqual(c.snapshot.peerFingerprint, v.identities["sender"]!.shortFP)
        XCTAssertNil(a.terminalReason, "active host must stay connected")
        c.send(.touch(phase: .began, x: 0.5, y: 0.5, t: nil))
        XCTAssertNotNil(a.waitForFrame("touch"))

        // Host A reconnects (stale connection): the new session replaces the old one.
        let a2 = tlsClient(port, as: hostA)
        XCTAssertNotNil(a2.waitForFrame("hello"))
        wait(for: [a.terminal], timeout: 5)
        XCTAssertTrue(a2.frames(ofType: "busy").isEmpty)
        try a2.send(Data(#"{"type":"welcome","pv":3,"min":1}"#.utf8))
        XCTAssertTrue(waitUntil { c.snapshot.phase == .streaming })
        c.send(.touch(phase: .ended, x: 0.5, y: 0.5, t: nil))
        XCTAssertEqual(a2.waitForFrame("touch")?.string("phase"), "ended")
        XCTAssertEqual(a.frames(ofType: "touch").count, 1, "the replaced session gets nothing more")
    }

    func testUSBWhileWiFiActiveIsBusy() throws {
        let receiver = try importIdentity("receiver")
        let hostA = try importIdentity("sender")
        let c = makeController()
        let ready = recorder.expectation("wifi ready") {
            if case .listenerReady(MTLSListener.name, _) = $0 { return true } else { return false }
        }
        try c.startWiFi(identity: receiver, authorizedSenderPins: [v.identities["sender"]!.fingerprint])
        wait(for: [ready], timeout: 5)
        let usbPort = try startUSB(c)
        let a = tlsClient(try XCTUnwrap(c.wifiPort), as: hostA)
        XCTAssertNotNil(a.waitForFrame("hello"))
        let usb = connectUSB(usbPort)
        XCTAssertEqual(usb.waitForFrame("busy")?.string("activeHost"), v.identities["sender"]!.shortFP)
        wait(for: [usb.terminal], timeout: 5)
        XCTAssertNil(a.terminalReason)
    }

    func testStatsPayloadShape() throws {
        let c = makeController()
        let payload = c.queue.sync { c.statsPayload() }
        let stats = try XCTUnwrap(ControlMessage(payload: payload))
        XCTAssertEqual(stats.type, "stats")
        XCTAssertEqual(stats.double("fps"), 0)
        XCTAssertNotNil(stats.int("displayDrops"))
        XCTAssertEqual(Demux.classify(payload), .control)
    }
}
