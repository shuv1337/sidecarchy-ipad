import Network
import XCTest
@testable import Sidecarchy

final class USBLoopbackListenerTests: XCTestCase {
    private let hello = HelloMessage(pixelsWide: 2732, pixelsHigh: 2048, scale: 2.0, id: "22e83a66-354d-47ec-b557-f3e913d9ecbb")
    private var listeners: [USBLoopbackListener] = []
    private var clients: [TestClient] = []

    override func tearDown() {
        clients.forEach { $0.cancel() }
        listeners.forEach { $0.stop() }
    }

    func testParametersAreLoopbackOnly() {
        let params = USBLoopbackListener.parameters(port: 9000)
        XCTAssertEqual(params.requiredInterfaceType, .loopback)
        XCTAssertEqual(params.requiredLocalEndpoint, .hostPort(host: .ipv4(.loopback), port: 9000))
        XCTAssertFalse(params.allowLocalEndpointReuse)
        XCTAssertFalse(params.includePeerToPeer)
    }

    func testParametersEnableTCPNoDelayWhilePreservingLoopbackInvariants() throws {
        let params = USBLoopbackListener.parameters(port: 9000)
        let tcp = try XCTUnwrap(params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)
        XCTAssertTrue(tcp.noDelay)
        XCTAssertEqual(params.requiredInterfaceType, .loopback)
        XCTAssertEqual(params.requiredLocalEndpoint, .hostPort(host: .ipv4(.loopback), port: 9000))
        XCTAssertFalse(params.allowLocalEndpointReuse)
        XCTAssertFalse(params.includePeerToPeer)
    }

    /// Starts a listener, waiting for ready or failure.
    private func start(port: NWEndpoint.Port, recorder: EventRecorder) throws -> (USBLoopbackListener, TransportEvent) {
        let l = USBLoopbackListener(port: port, hello: hello, events: recorder.handler)
        listeners.append(l)
        let settled = recorder.expectation("settled") {
            switch $0 {
            case .listenerReady, .listenerFailed: return true
            default: return false
            }
        }
        try l.start()
        wait(for: [settled], timeout: 5)
        let event = recorder.all.first { if case .listenerReady = $0 { return true }; if case .listenerFailed = $0 { return true }; return false }!
        return (l, event)
    }

    /// Prefers the real `127.0.0.1:9000`; falls back to an ephemeral loopback port if 9000 is busy on the host.
    func testBindsLoopbackAndServesHello() throws {
        var recorder = EventRecorder()
        var (listener, event) = try start(port: 9000, recorder: recorder)
        if case .listenerFailed(_, let detail) = event {
            XCTAssertTrue(detail.contains("in use"), detail)
            XCTAssertFalse(listener.isListening, "must fail closed")
            recorder = EventRecorder()
            (listener, event) = try start(port: .any, recorder: recorder)
        }
        guard case .listenerReady(_, let port) = event else { return XCTFail("listener did not start: \(event.logLine)") }
        XCTAssertNotEqual(port, 0)

        let connected = recorder.expectation("loopback connection") {
            if case .loopbackConnection = $0 { return true } else { return false }
        }
        let c = TestClient(port: port, parameters: .tcp)
        clients.append(c)
        c.start()
        let frame = c.expectFrames(1)
        wait(for: [c.ready, connected, frame], timeout: 10)
        let msg = try XCTUnwrap(ControlMessage(payload: c.frames[0]))
        XCTAssertEqual(msg.type, "hello")
        XCTAssertEqual(msg.int("pv"), 3)
    }

    func testStopClosesActiveSessionAndStampsPV() throws {
        let recorder = EventRecorder()
        let legacy = HelloMessage(pixelsWide: 1, pixelsHigh: 1, scale: 1.0, id: "x", pv: nil)
        let l = USBLoopbackListener(port: .any, hello: legacy, events: recorder.handler)
        listeners.append(l)
        XCTAssertEqual(l.streamingHello.pv, 3)
        let ready = recorder.expectation("ready") { if case .listenerReady = $0 { return true } else { return false } }
        try l.start()
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(l.port)
        let c = TestClient(port: port, parameters: .tcp)
        clients.append(c)
        c.start()
        let frame = c.expectFrames(1)
        wait(for: [c.ready, frame], timeout: 10)
        XCTAssertEqual(ControlMessage(payload: c.frames[0])?.int("pv"), 3)
        XCTAssertEqual(l.trackedConnectionCount, 1)
        l.stop()
        XCTAssertEqual(l.trackedConnectionCount, 0)
        XCTAssertFalse(l.isListening)
        wait(for: [c.terminal], timeout: 10)
        XCTAssertEqual(c.frames.count, 1)
        XCTAssertNil(c.framingError)
    }

    func testPortInUseFailsClosed() throws {
        let first = EventRecorder()
        let (_, event) = try start(port: .any, recorder: first)
        guard case .listenerReady(_, let port) = event else { return XCTFail("first listener failed: \(event.logLine)") }

        let second = EventRecorder()
        let (listener2, event2) = try start(port: NWEndpoint.Port(rawValue: port)!, recorder: second)
        guard case .listenerFailed(_, let detail) = event2 else {
            return XCTFail("second bind on :\(port) must fail closed, got \(event2.logLine)")
        }
        XCTAssertTrue(detail.contains("already in use"), detail)
        XCTAssertFalse(listener2.isListening)
    }

    func testNotReachableFromNonLoopbackAddress() throws {
        guard let lan = NetworkInterfaces.ipv4Addresses().first else {
            throw XCTSkip("no non-loopback IPv4 address available")
        }
        let recorder = EventRecorder()
        let (_, event) = try start(port: .any, recorder: recorder)
        guard case .listenerReady(_, let port) = event else { return XCTFail(event.logLine) }

        let conn = NWConnection(host: NWEndpoint.Host(lan.address), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let outcome = XCTestExpectation(description: "non-loopback connect refused")
        let box = StateBox()
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: box.set("ready"); outcome.fulfill()
            case .failed(let e), .waiting(let e): box.set("\(e)"); outcome.fulfill()
            default: break
            }
        }
        conn.start(queue: .global())
        wait(for: [outcome], timeout: 10)
        conn.cancel()
        XCTAssertNotEqual(box.value, "ready", "listener must not be reachable via \(lan.interface)")
        XCTAssertFalse(recorder.all.contains { if case .loopbackConnection = $0 { return true } else { return false } })
    }
}

private final class StateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = ""
    var value: String { lock.lock(); defer { lock.unlock() }; return _value }
    func set(_ v: String) { lock.lock(); _value = v; lock.unlock() }
}
