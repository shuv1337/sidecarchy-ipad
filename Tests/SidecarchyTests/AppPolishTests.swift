import UIKit
import XCTest
@testable import Sidecarchy

@MainActor
final class AppPolishTests: XCTestCase {
    private let geometry = DisplayGeometry(pixelsWide: 2732, pixelsHigh: 2048, scale: 2)

    func testEncryptedWiFiRequiresPinnedFingerprintAndTLS13() {
        var s = SessionSnapshot(geometry: geometry)
        s.phase = .streaming
        s.transport = .wifi
        s.peerFingerprint = "abcd"
        s.tlsVersion = "TLS 1.3"
        XCTAssertTrue(StatusPillView.isEncryptedWiFi(s))
        XCTAssertEqual(StatusPillView.transportText(s), "Encrypted Wi-Fi")
        XCTAssertEqual(StatusPillView.transportSymbol(s), "lock.fill")

        s.tlsVersion = "TLS 1.2"
        XCTAssertFalse(StatusPillView.isEncryptedWiFi(s))
        XCTAssertEqual(StatusPillView.transportText(s), "Wi-Fi")
        XCTAssertNotEqual(StatusPillView.transportSymbol(s), "lock.fill")

        s.tlsVersion = "TLS 1.3"
        s.peerFingerprint = nil
        XCTAssertFalse(StatusPillView.isEncryptedWiFi(s))
        XCTAssertNotEqual(StatusPillView.transportSymbol(s), "lock.fill")

        s.transport = .usb
        XCTAssertEqual(StatusPillView.transportText(s), "USB-C")
    }

    func testDroppedDecodedFramesAreRendered() {
        var s = SessionSnapshot(geometry: geometry)
        XCTAssertNil(StatusPillView.droppedText(s))
        s.droppedDecodedFrames = 12
        XCTAssertEqual(StatusPillView.droppedText(s), "12 dropped")
    }

    func testSnapshotsAreAppliedInFIFOOrder() {
        let model = Phase0Model()
        var phases: [SessionSnapshot.Phase] = []
        model.onPhaseChange = { phases.append($0) }
        let deliver = try! XCTUnwrap(model.controller.onSnapshot)
        let cycle: [SessionSnapshot.Phase] = [.streaming, .idle, .handshaking]
        let rounds = 100
        let g = geometry
        DispatchQueue.global(qos: .userInitiated).sync {
            for _ in 0..<rounds {
                for phase in cycle {
                    var s = SessionSnapshot(geometry: g)
                    s.phase = phase
                    deliver(s)
                }
            }
        }
        XCTAssertTrue(waitUntil { phases.count == rounds * cycle.count }, "got \(phases.count)")
        XCTAssertEqual(phases, Array(Array(repeating: cycle, count: rounds).joined()), "rapid transitions must apply in order")
        XCTAssertEqual(model.snapshot.phase, .handshaking)
    }
}
