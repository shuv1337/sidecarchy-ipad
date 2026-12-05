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

    private func makeController(
        usbPort: NWEndpoint.Port = .any,
        watchdog: TimeInterval? = nil,
        configure: (inout DisplaySessionController.Configuration) -> Void = { _ in }
    ) -> DisplaySessionController {
        var config = DisplaySessionController.Configuration()
        config.usbPort = usbPort
        config.wifiPort = .any
        config.wifiLoopbackOnly = true
        config.watchdogTimeout = watchdog
        configure(&config)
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

    // MARK: USB ownership

    func testSecondUSBConnectionGetsBusyAndDoesNotEvictActiveUSBSession() throws {
        let c = makeController()
        let port = try startUSB(c)
        let a = try welcomedUSBClient(c, port: port)

        let b = connectUSB(port)
        let busy = try XCTUnwrap(b.waitForFrame("busy"), "second USB connection must be told busy")
        XCTAssertEqual(busy.string("activeHost"), "USB-C")
        wait(for: [b.terminal], timeout: 5)
        XCTAssertEqual(b.frames.count, 1, "busy USB peer receives no hello: \(b.frames.compactMap { controlType($0) })")

        // The healthy incumbent is untouched.
        XCTAssertNil(a.terminalReason, "active USB session must not be evicted")
        XCTAssertEqual(c.snapshot.phase, .streaming)
        c.send(.touch(phase: .began, x: 0.5, y: 0.5, t: nil))
        XCTAssertNotNil(a.waitForFrame("touch"))
        XCTAssertTrue(b.frames(ofType: "touch").isEmpty)
    }

    func testOnlySamePinnedWiFiHostMayReplace() {
        let fpA = SPKIFingerprint(spkiDER: Data([1, 2, 3]))
        let fpB = SPKIFingerprint(spkiDER: Data([4, 5, 6]))
        func wifi(_ fp: SPKIFingerprint?) -> SessionPeer {
            SessionPeer(transport: .wifi, endpoint: "e", fingerprint: fp, tlsVersion: "TLS 1.3", cipherSuite: nil)
        }
        XCTAssertTrue(DisplaySessionController.canReplace(wifi(fpA), with: wifi(fpA)))
        XCTAssertFalse(DisplaySessionController.canReplace(wifi(fpA), with: wifi(fpB)))
        XCTAssertFalse(DisplaySessionController.canReplace(wifi(nil), with: wifi(nil)), "unverified peers never match")
        XCTAssertFalse(DisplaySessionController.canReplace(.usb(endpoint: "a"), with: .usb(endpoint: "b")), "USB never replaces USB")
        XCTAssertFalse(DisplaySessionController.canReplace(.usb(endpoint: "a"), with: wifi(fpA)))
        XCTAssertFalse(DisplaySessionController.canReplace(wifi(fpA), with: .usb(endpoint: "a")))
    }

    // MARK: Background admission

    func testReconnectWhileBackgroundedIsRefusedThenSucceedsAfterForeground() throws {
        let receiver = try importIdentity("receiver")
        let host = try importIdentity("sender")
        let c = makeController()
        let wifiReady = recorder.expectation("wifi ready") {
            if case .listenerReady(MTLSListener.name, _) = $0 { return true } else { return false }
        }
        try c.startWiFi(identity: receiver, authorizedSenderPins: [v.identities["sender"]!.fingerprint])
        wait(for: [wifiReady], timeout: 5)
        let usbPort = try startUSB(c)
        let wifiPort = try XCTUnwrap(c.wifiPort)

        let flushed = expectation(description: "idle background flush")
        c.sceneDidEnterBackground { flushed.fulfill() }
        wait(for: [flushed], timeout: 2)
        XCTAssertFalse(c.isAdmittingSessions)

        // Linux's sleep-redial over USB: never admitted, never sent hello.
        let usb = connectUSB(usbPort)
        wait(for: [usb.terminal], timeout: 5)
        XCTAssertEqual(usb.rawBytes.count, 0, "backgrounded receiver must not send hello: \(Hex.encode(usb.rawBytes))")
        // And over Wi-Fi: mTLS may complete, but no session and no hello.
        let wifi = tlsClient(wifiPort, as: host)
        wait(for: [wifi.terminal], timeout: 10)
        XCTAssertTrue(wifi.frames.isEmpty, "backgrounded receiver must not send hello over Wi-Fi")
        XCTAssertEqual(c.snapshot.phase, .idle)

        // Listeners stay configured and bound throughout.
        XCTAssertTrue(c.isUSBListening)
        XCTAssertTrue(c.isWiFiListening)
        XCTAssertTrue(c.snapshot.usbEnabled)
        XCTAssertTrue(c.snapshot.wifiEnabled)

        // Foreground again: the same redial now succeeds.
        c.sceneWillEnterForeground()
        XCTAssertTrue(waitUntil { c.isAdmittingSessions })
        let again = try welcomedUSBClient(c, port: usbPort)
        XCTAssertEqual(again.frames(ofType: "hello").count, 1)
        XCTAssertEqual(c.snapshot.transport, .usb)
    }

    // MARK: Background flush deadline

    func testStalledSleepingFlushForceClosesWithinDeadline() throws {
        let c = makeController { $0.closeFlushDeadline = 0.5 }
        let port = try startUSB(c)
        let client = try welcomedUSBClient(c, port: port)
        // The peer stops draining: `.contentProcessed` never arrives for anything sent from now on.
        c.withActiveSession { $0?.holdSendCompletions = true }

        let flushed = expectation(description: "background flush callback")
        let started = Date()
        c.sceneDidEnterBackground { flushed.fulfill() }
        XCTAssertTrue(waitUntil(timeout: 1) { c.withActiveSession { $0?.closing } == true })
        // Nothing else may be queued after `sleeping`.
        c.send(.touch(phase: .began, x: 0.1, y: 0.1, t: nil))
        wait(for: [flushed], timeout: 3)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(elapsed, 0.4, "closed before the flush deadline")
        XCTAssertLessThan(elapsed, 2.0, "a stalled flush must be force-closed at the deadline")
        wait(for: [client.terminal], timeout: 5)
        XCTAssertNotNil(client.frames(ofType: "sleeping").first)
        XCTAssertTrue(client.frames(ofType: "touch").isEmpty, "no input after sleeping")
        XCTAssertTrue(waitUntil { c.snapshot.phase == .idle })
        XCTAssertNil(c.withActiveSession { $0 })
    }

    func testSendThenCloseBlocksFurtherFrames() throws {
        let c = makeController()
        let port = try startUSB(c)
        let client = try welcomedUSBClient(c, port: port)
        c.withActiveSession { $0?.holdSendCompletions = true }
        c.disconnect()
        XCTAssertTrue(waitUntil { c.withActiveSession { $0?.closing } == true })
        c.send(.touch(phase: .began, x: 0.1, y: 0.1, t: nil))
        c.withActiveSession { session in
            session?.send(ControlMessage.simple("kf"))
            session?.send(ControlMessage.ping(t: 1))
            session?.releaseHeldSendCompletions()
        }
        wait(for: [client.terminal], timeout: 5)
        XCTAssertEqual(client.frames.compactMap { controlType($0) }.last, "closing")
        XCTAssertTrue(client.frames(ofType: "touch").isEmpty)
        XCTAssertTrue(client.frames(ofType: "kf").isEmpty)
    }

    // MARK: Pre-stream deadlines and welcome validation

    func testMissingWelcomeTimesOutAndFreesTheSlot() throws {
        let c = makeController { $0.welcomeTimeout = 0.4 }
        let port = try startUSB(c)
        let silent = connectUSB(port)
        XCTAssertNotNil(silent.waitForFrame("hello"))
        XCTAssertEqual(c.snapshot.phase, .handshaking)
        wait(for: [silent.terminal], timeout: 3)
        XCTAssertTrue(waitUntil { c.snapshot.phase == .idle }, "a silent peer must not hold the active slot")
        XCTAssertTrue(silent.frames(ofType: "ping").isEmpty)
        // The slot is free for the next sender.
        let next = try welcomedUSBClient(c, port: port)
        XCTAssertTrue(next.frames(ofType: "busy").isEmpty)
    }

    func testIncompatibleWelcomeIsRejected() throws {
        let c = makeController()
        let port = try startUSB(c)
        let bad = [
            #"{"type":"welcome","pv":2,"min":1}"#,
            #"{"type":"welcome","pv":5,"min":4}"#,
            #"{"type":"welcome","pv":3,"min":1,"codec":"hevc"}"#,
            #"{"type":"welcome","pv":"3","min":1}"#,
            #"{"type":"welcome","pv":3.5,"min":1}"#,
            #"{"type":"welcome","pv":2.99999999999999999,"min":1}"#,
            #"{"type":"welcome","pv":3,"codec":"h264"}"#,
            #"{"type":"welcome","pv":true}"#,
            #"{"type":"welcome"}"#,
        ]
        for json in bad {
            let client = connectUSB(port)
            XCTAssertNotNil(client.waitForFrame("hello"), json)
            try client.send(Data(json.utf8))
            wait(for: [client.terminal], timeout: 5)
            XCTAssertTrue(client.frames(ofType: "ping").isEmpty, "no ping after rejected \(json)")
            XCTAssertTrue(waitUntil { c.snapshot.phase == .idle }, json)
        }
        XCTAssertFalse(recorder.all.contains {
            if case .controlFrame(_, "welcome", let summary) = $0 { return !summary.hasPrefix("rejected") } else { return false }
        }, "no invalid welcome may be accepted")
    }

    func testWelcomeCompatibilityRules() {
        func problem(_ json: String) -> String? {
            StreamSession.welcomeProblem(ControlMessage(payload: Data(json.utf8))!)
        }
        XCTAssertNil(problem(#"{"type":"welcome","pv":3,"min":1,"codec":"h264"}"#))
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":3}"#), "min is required")
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":2.99999999999999999,"min":1}"#), "must not round to 3")
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":3,"min":0.99999999999999999}"#))
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":3.0,"min":1}"#), "integer literals only")
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":3,"min":true}"#))
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":4294967296,"min":1}"#))
        XCTAssertNil(problem(#"{"type":"welcome","pv":4,"min":2}"#), "newer sender that still supports pv 3")
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":4}"#), "pv 4 only")
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":3,"min":4}"#), "min > pv")
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":3,"min":"1"}"#))
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":3,"codec":null}"#))
        XCTAssertNotNil(problem(#"{"type":"welcome","pv":-3}"#))
    }

    func testVideoIsGatedOnWelcomeButPreWelcomePingIsAllowed() throws {
        let stream = try H264TestStream.make(width: 160, height: 96, frameCount: 2)
        let c = makeController()
        let port = try startUSB(c)
        let client = connectUSB(port)
        XCTAssertNotNil(client.waitForFrame("hello"))

        // USB health ping before welcome: accepted, session stays up.
        try client.send(Data(#"{"type":"ping","drops":0,"capFps":60}"#.utf8))
        // Video before welcome: never decoded, never triggers a keyframe request.
        try client.send(stream.payload(0))
        try client.send(stream.payload(1))
        _ = waitUntil(timeout: 0.5) { false }
        XCTAssertNil(client.terminalReason, "pre-welcome ping must not close the session")
        XCTAssertEqual(c.snapshot.phase, .handshaking)
        XCTAssertEqual(c.decoder.stats.submitted, 0, "video before welcome must not be decoded")
        XCTAssertEqual(c.decoder.stats.droppedAwaitingKeyframe, 0)
        XCTAssertTrue(client.frames(ofType: "kf").isEmpty)
        XCTAssertEqual(c.withActiveSession { $0?.preWelcomeVideoDropped }, 2)

        try client.send(Data(#"{"type":"welcome","pv":3,"min":1,"codec":"h264"}"#.utf8))
        XCTAssertTrue(waitUntil { c.snapshot.phase == .streaming })
        try client.send(stream.payload(0))
        XCTAssertTrue(waitUntil { c.decoder.stats.decoded == 1 }, "\(c.decoder.stats)")
    }

    // MARK: Outbound backpressure

    func testBackpressureCoalescesMotionAndPreservesTransitionsAndControl() throws {
        let c = makeController { $0.maxOutstandingInputMessages = 4 }
        let port = try startUSB(c)
        let client = try welcomedUSBClient(c, port: port)
        c.withActiveSession { $0?.holdSendCompletions = true }

        // Fills the 4-message window.
        c.send(.touch(phase: .began, x: 0.10, y: 0.5, t: nil))
        for x in [0.11, 0.12, 0.13] { c.send(.touch(phase: .moved, x: x, y: 0.5, t: nil)) }
        // Backpressured from here on.
        for i in 1...20 { c.send(.touch(phase: .moved, x: 0.2 + Double(i) / 100, y: 0.5, t: nil)) }
        c.send(.touch(phase: .ended, x: 0.40, y: 0.5, t: nil))
        for _ in 1...5 { c.send(.scroll(dx: 1, dy: -2)) }
        c.send(.pencil(.init(phase: .down, x: 0.6, y: 0.6, pressure: 0.5, azimuth: 0, altitude: 1, rotation: nil, t: nil)))
        for i in 1...3 { c.send(.pencil(.init(phase: .move, x: 0.6 + Double(i) / 100, y: 0.6, pressure: 0.5, azimuth: 0, altitude: 1, rotation: nil, t: nil))) }
        c.send(.pencil(.init(phase: .up, x: 0.63, y: 0.6, pressure: 0, azimuth: 0, altitude: 1, rotation: nil, t: nil)))

        XCTAssertNotNil(client.waitForFrame("touch", atLeast: 4))
        _ = waitUntil(timeout: 0.3) { false }
        XCTAssertEqual(client.frames(ofType: "touch").count, 4, "nothing beyond the window while backpressured")
        let (pending, coalesced) = c.withActiveSession { ($0?.pendingInputCount, $0?.coalescedInputCount) }
        XCTAssertEqual(pending, 6, "moved, ended, scroll, pencil down, pencil move, pencil up")
        XCTAssertEqual(coalesced, 19 + 4 + 2)
        // Control is never dropped, but waits behind already-queued input (wire order = call order).
        c.withActiveSession { $0?.send(ControlMessage.simple("kf")) }
        _ = waitUntil(timeout: 0.2) { false }
        XCTAssertTrue(client.frames(ofType: "kf").isEmpty, "kf must not overtake queued input")

        c.withActiveSession { $0?.releaseHeldSendCompletions() }
        XCTAssertNotNil(client.waitForFrame("kf"))
        let order = client.frames.compactMap { controlType($0) }.filter { $0 != "ping" }
        XCTAssertEqual(order.firstIndex(of: "kf"), order.lastIndex(of: "pencil").map { $0 + 1 }, "\(order)")
        let touches = client.frames(ofType: "touch")
        XCTAssertEqual(touches.compactMap { $0.string("phase") }, ["began", "moved", "moved", "moved", "moved", "ended"])
        XCTAssertEqual(touches[4].double("x") ?? 0, 0.40, accuracy: 1e-9, "only the latest motion survives")
        let scrolls = client.frames(ofType: "scroll")
        XCTAssertEqual(scrolls.count, 1)
        XCTAssertEqual(scrolls.first?.double("dx"), 5, "scroll deltas accumulate")
        XCTAssertEqual(scrolls.first?.double("dy"), -10)
        let pencils = client.frames(ofType: "pencil")
        XCTAssertEqual(pencils.compactMap { $0.string("phase") }, ["down", "move", "up"])
        XCTAssertEqual(pencils[1].double("x") ?? 0, 0.63, accuracy: 1e-9)

        // Terminal control still goes out.
        c.disconnect()
        XCTAssertNotNil(client.waitForFrame("closing"))
        wait(for: [client.terminal], timeout: 5)
    }

    func testQueuedReleaseIsSentBeforeTerminalFrame() throws {
        let c = makeController { $0.maxOutstandingInputMessages = 1 }
        let port = try startUSB(c)
        let client = try welcomedUSBClient(c, port: port)
        c.withActiveSession { $0?.holdSendCompletions = true }
        c.send(.touch(phase: .began, x: 0.1, y: 0.5, t: nil))
        for x in [0.2, 0.3] { c.send(.touch(phase: .moved, x: x, y: 0.5, t: nil)) }
        c.send(.touch(phase: .ended, x: 0.3, y: 0.5, t: nil))
        XCTAssertEqual(c.withActiveSession { $0?.pendingInputCount }, 2, "moved + ended queued")

        c.disconnect()
        c.withActiveSession { $0?.releaseHeldSendCompletions() }
        wait(for: [client.terminal], timeout: 5)
        let order = client.frames.compactMap { controlType($0) }.filter { $0 != "ping" }
        XCTAssertEqual(order.suffix(3), ["touch", "touch", "closing"], "\(order)")
        XCTAssertEqual(client.frames(ofType: "touch").compactMap { $0.string("phase") }, ["began", "ended"], "stale motion dropped")
    }

    func testByteCapCountsTheNextFrame() throws {
        let c = makeController { $0.maxOutstandingInputMessages = 1000 }
        let port = try startUSB(c)
        let client = try welcomedUSBClient(c, port: port)
        let began = InputEvent.touch(phase: .began, x: 0.5, y: 0.5, t: nil)
        let ended = InputEvent.touch(phase: .ended, x: 0.5, y: 0.5, t: nil)
        let frame = Framing.headerLength + began.jsonData().count
        XCTAssertEqual(frame, Framing.headerLength + ended.jsonData().count)
        let (sent, pending, outstanding, cap) = c.withActiveSession { s -> (Int, Int, Int, Int) in
            guard let s else { return (0, 0, 0, 0) }
            s.holdSendCompletions = true
            let base = s.outstandingBytes
            // Room for 2.5 frames: a third would cross the cap even though outstanding < cap.
            s.maxOutstandingBytes = base + 2 * frame + frame / 2
            for e in [began, ended, began, ended] { s.sendInput(e) }
            return ((s.outstandingBytes - base) / frame, s.pendingInputCount, s.outstandingBytes, s.maxOutstandingBytes)
        }
        XCTAssertEqual(sent, 2)
        XCTAssertEqual(pending, 2)
        XCTAssertLessThan(outstanding, cap, "the old `outstanding >= cap` check would have sent a third")
        XCTAssertGreaterThan(outstanding + frame, cap)

        // An idle connection always admits one frame, however small the cap.
        c.withActiveSession { $0?.releaseHeldSendCompletions() }
        XCTAssertNotNil(client.waitForFrame("touch", atLeast: 4))
        XCTAssertTrue(waitUntil { c.withActiveSession { $0?.outstandingBytes } == 0 })
        let idle = c.withActiveSession { s -> (Int, Int)? in
            guard let s else { return nil }
            s.holdSendCompletions = true
            s.maxOutstandingBytes = 1
            s.sendInput(began)
            s.sendInput(ended)
            return (s.pendingInputCount, s.outstandingBytes)
        }
        XCTAssertEqual(idle?.0, 1, "second frame waits")
        XCTAssertEqual(idle?.1, frame, "first frame went out despite exceeding the cap")
        c.withActiveSession { $0?.releaseHeldSendCompletions() }
    }

    func testControlFramesAndFinalCloseShareTheFramed64KiBWindow() throws {
        let c = makeController {
            $0.closeFlushDeadline = 5
            $0.statsInterval = 60
        }
        let port = try startUSB(c)
        let client = try welcomedUSBClient(c, port: port)
        XCTAssertNotNil(client.waitForFrame("ping"))
        XCTAssertTrue(waitUntil { c.withActiveSession { $0?.outstandingBytes } == 0 })
        let cap = 64 * 1024
        let controls = (1...3).map { marker -> Data in
            let prefix = #"{"type":"control\#(marker)","pad":""#
            let suffix = "\"}"
            let padding = cap - Framing.headerLength - prefix.utf8.count - suffix.utf8.count
            return Data((prefix + String(repeating: "x", count: padding) + suffix).utf8)
        }
        let ended = InputEvent.touch(phase: .ended, x: 0.5, y: 0.5, t: nil)
        let closing = ControlMessage.simple("closing")
        c.withActiveSession { active in
            guard let session = active else { return XCTFail("No active session") }
            session.holdSendCompletions = true
            session.send(controls[0])
            XCTAssertEqual(session.outstandingBytes, cap)
            session.send(controls[1])
            session.sendInput(.touch(phase: .moved, x: 0.5, y: 0.5, t: nil))
            session.sendInput(ended)
            session.send(controls[2])
            XCTAssertEqual(session.outstandingBytes, cap)
            XCTAssertEqual(session.pendingInputCount, 4)

            session.sendThenClose(closing, reason: "test close")
            XCTAssertEqual(session.outstandingBytes, cap)
            XCTAssertEqual(session.pendingInputCount, 4, "drop motion; keep controls and release; append closing")
        }

        let remaining = [controls[1], ended.jsonData(), controls[2], closing]
        for (index, expected) in remaining.enumerated() {
            XCTAssertTrue(waitUntil { c.withActiveSession { $0?.heldSendCompletionCount } == 1 })
            c.withActiveSession { active in
                guard let session = active else { return XCTFail("Session closed before the final completion") }
                session.releaseNextHeldSendCompletion()
                XCTAssertEqual(session.outstandingBytes, Framing.headerLength + expected.count)
                XCTAssertLessThanOrEqual(session.outstandingBytes, cap)
                XCTAssertEqual(session.pendingInputCount, remaining.count - index - 1)
            }
        }
        XCTAssertNotNil(client.waitForFrame("closing"))
        XCTAssertEqual(client.frames.suffix(5), [controls[0]] + remaining)
        XCTAssertTrue(waitUntil { c.withActiveSession { $0?.heldSendCompletionCount } == 1 })
        XCTAssertNil(client.terminalReason, "the terminal frame completion is still held")
        c.withActiveSession { $0?.releaseNextHeldSendCompletion() }
        wait(for: [client.terminal], timeout: 5)
    }

    // MARK: Listener handles

    func testListenerHandleIsStoredOnlyAfterSuccessfulStart() throws {
        let c = makeController()
        _ = try startUSB(c)
        XCTAssertTrue(waitUntil { c.snapshot.usbEnabled })

        struct Injected: Error {}
        c.failNextListenerStart = Injected()
        XCTAssertThrowsError(try c.startUSB(receiverID: nil))
        XCTAssertFalse(c.isUSBListening)
        XCTAssertNil(c.usbPort)
        XCTAssertTrue(waitUntil { !c.snapshot.usbEnabled }, "a listener whose start() threw must not be reported as enabled")

        // The configuration is kept, so becoming active retries it.
        XCTAssertEqual(c.ensureListeners(), [USBLoopbackListener.name])
        XCTAssertTrue(waitUntil { c.isUSBListening && c.snapshot.usbEnabled })
    }
}
