import UIKit
import XCTest
@testable import Sidecarchy

/// Drives `InputCaptureView`'s touch logic with value samples and a manual hold timer.
@MainActor
final class InputCaptureTests: XCTestCase {
    @MainActor
    private final class Harness {
        let view = InputCaptureView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        var events: [InputEvent] = []
        private var holds: [@MainActor @Sendable () -> Void] = []

        init() {
            view.mapper = CoordinateMapper(videoContentRect: CGRect(x: 0, y: 0, width: 200, height: 100), videoSize: CGSize(width: 2000, height: 1000))
            view.onEvent = { [unowned self] in self.events.append($0) }
            view.scheduleHold = { [unowned self] delay, block in
                XCTAssertEqual(delay, InputCaptureView.holdInterval)
                self.holds.append(block)
            }
        }

        var pendingHolds: Int { holds.count }

        /// Fires every scheduled hold timer (stale ones must be no-ops).
        func elapseHold() {
            let fired = holds
            holds.removeAll()
            fired.forEach { $0() }
        }

        var touches: [(phase: InputEvent.TouchPhase, x: Double, y: Double)] {
            events.compactMap { if case .touch(let p, let x, let y, _) = $0 { return (p, x, y) } else { return nil } }
        }

        var touchPhases: [InputEvent.TouchPhase] { touches.map(\.phase) }

        var pencilPhases: [InputEvent.PencilPhase] {
            events.compactMap { if case .pencil(let s) = $0 { return s.phase } else { return nil } }
        }
    }

    private func finger(_ id: Int, _ x: CGFloat, _ y: CGFloat) -> TouchSample {
        TouchSample(id: id, type: .direct, location: CGPoint(x: x, y: y), timestamp: ProcessInfo.processInfo.systemUptime)
    }

    private func pencil(_ id: Int, _ x: CGFloat, _ y: CGFloat) -> TouchSample {
        TouchSample(id: id, type: .pencil, location: CGPoint(x: x, y: y), timestamp: ProcessInfo.processInfo.systemUptime, force: 1, maximumPossibleForce: 4, azimuth: 0.5, altitude: 1)
    }

    func testSingleTapFlushesBeganThenEnded() {
        let h = Harness()
        h.view.handleBegan([finger(1, 100, 50)], activeFingers: 1)
        XCTAssertTrue(h.events.isEmpty, "began is held for the multi-touch window")
        h.view.handleEnded([finger(1, 101, 50)], cancelled: false, remainingFingers: 0)
        XCTAssertEqual(h.touchPhases, [.began, .ended])
        XCTAssertEqual(h.touches[0].x, 0.5, accuracy: 1e-9, "began is reported at the touch-down point")
        XCTAssertEqual(h.touches[0].y, 0.5, accuracy: 1e-9)
        h.elapseHold()
        XCTAssertEqual(h.touchPhases, [.began, .ended], "a stale hold timer emits nothing")
    }

    func testFingerDragBeyondSlopFlushesBeganImmediately() {
        let h = Harness()
        h.view.handleBegan([finger(1, 20, 20)], activeFingers: 1)
        h.view.handleMoved([finger(1, 23, 21)])
        XCTAssertTrue(h.events.isEmpty, "movement within the drag slop stays pending")
        h.view.handleMoved([finger(1, 40, 20)])
        XCTAssertEqual(h.touchPhases, [.began, .moved])
        XCTAssertEqual(h.touches[0].x, 0.1, accuracy: 1e-9, "began at the original touch-down point")
        XCTAssertEqual(h.touches[1].x, 0.2, accuracy: 1e-9)
        h.view.handleMoved([finger(1, 41, 20)])
        h.view.handleEnded([finger(1, 41, 20)], cancelled: false, remainingFingers: 0)
        XCTAssertEqual(h.touchPhases, [.began, .moved, .moved, .ended])
    }

    func testHeldFingerBeginsAfterHoldInterval() {
        let h = Harness()
        h.view.handleBegan([finger(1, 50, 50)], activeFingers: 1)
        XCTAssertEqual(h.pendingHolds, 1)
        h.view.handleMoved([finger(1, 52, 50)])
        h.elapseHold()
        XCTAssertEqual(h.touchPhases, [.began, .moved], "began, then the latest in-slop position")
        h.view.handleMoved([finger(1, 53, 50)])
        h.view.handleEnded([finger(1, 53, 50)], cancelled: false, remainingFingers: 0)
        XCTAssertEqual(h.touchPhases, [.began, .moved, .moved, .ended])
    }

    func testApplePencilBeginsImmediately() {
        let h = Harness()
        h.view.handleBegan([pencil(9, 100, 50)], activeFingers: 0)
        XCTAssertEqual(h.pencilPhases, [.down], "pencil has no multi-finger ambiguity: down is sent at once")
        XCTAssertEqual(h.pendingHolds, 0)
        guard case .pencil(let down) = h.events[0] else { return XCTFail() }
        XCTAssertEqual(down.pressure ?? 0, 0.25, accuracy: 1e-9)
        h.view.handleMoved([pencil(9, 101, 50), pencil(9, 102, 50)])
        h.view.handleEnded([pencil(9, 102, 50)], cancelled: false, remainingFingers: 0)
        XCTAssertEqual(h.pencilPhases, [.down, .move, .move, .up])
        XCTAssertTrue(h.touches.isEmpty)
    }

    /// `coalescedTouches(for:)` returns `UITouch` copies with distinct object identities; they
    /// must carry the live touch's id or every pencil move is dropped as a foreign stroke.
    func testCoalescedPencilCopiesKeepTheParentTouchID() {
        let h = Harness()
        let parentID = 9
        h.view.handleBegan([pencil(parentID, 100, 50)], activeFingers: 0)
        let copies = [pencil(1001, 101, 50), pencil(1002, 102, 50), pencil(1003, 103, 50)]
        XCTAssertEqual(Set(copies.map(\.id)).count, 3, "copies have distinct identities")

        h.view.handleMoved(copies)
        XCTAssertEqual(h.pencilPhases, [.down], "unstamped copies never match the stroke")

        let stamped = InputCaptureView.stamp(copies, parentID: parentID)
        XCTAssertEqual(stamped.map(\.id), [parentID, parentID, parentID])
        XCTAssertEqual(stamped.map(\.location.x), [101, 102, 103])
        h.view.handleMoved(stamped)
        h.view.handleEnded([pencil(parentID, 103, 50)], cancelled: false, remainingFingers: 0)
        XCTAssertEqual(h.pencilPhases, [.down, .move, .move, .move, .up])
    }

    func testTwoFingerScrollNeverClicks() {
        let h = Harness()
        h.view.handleBegan([finger(1, 50, 50)], activeFingers: 1)
        h.view.handleBegan([finger(2, 80, 50)], activeFingers: 2)
        h.view.suppressFingerTouch() // scroll pan recognized
        for dy in stride(from: 0, to: 60, by: 10) {
            h.view.handleMoved([finger(1, 50, 50 + CGFloat(dy)), finger(2, 80, 50 + CGFloat(dy))])
        }
        h.elapseHold()
        h.view.handleEnded([finger(1, 50, 100)], cancelled: false, remainingFingers: 1)
        h.view.handleEnded([finger(2, 80, 100)], cancelled: false, remainingFingers: 0)
        XCTAssertTrue(h.touches.isEmpty, "two-finger scroll must emit zero touch events (no click): \(h.touchPhases)")

        // Both fingers landing in the same event are suppressed too.
        h.view.handleBegan([finger(3, 50, 50), finger(4, 80, 50)], activeFingers: 2)
        h.view.handleMoved([finger(3, 50, 90), finger(4, 80, 90)])
        h.view.handleEnded([finger(3, 50, 90), finger(4, 80, 90)], cancelled: false, remainingFingers: 0)
        h.elapseHold()
        XCTAssertTrue(h.touches.isEmpty)

        // Once all fingers lift, a single tap works again.
        h.view.handleBegan([finger(5, 100, 50)], activeFingers: 1)
        h.view.handleEnded([finger(5, 100, 50)], cancelled: false, remainingFingers: 0)
        XCTAssertEqual(h.touchPhases, [.began, .ended])
    }

    func testFourFingerGestureNeverClicks() {
        let h = Harness()
        h.view.handleBegan([finger(1, 20, 50)], activeFingers: 1)
        h.view.handleBegan([finger(2, 60, 50), finger(3, 100, 50)], activeFingers: 3)
        h.view.handleBegan([finger(4, 140, 50)], activeFingers: 4)
        h.view.handleMoved([finger(1, 20, 10), finger(2, 60, 10), finger(3, 100, 10), finger(4, 140, 10)])
        h.elapseHold()
        h.view.handleEnded([finger(1, 20, 10), finger(2, 60, 10)], cancelled: false, remainingFingers: 2)
        h.view.handleEnded([finger(3, 100, 10), finger(4, 140, 10)], cancelled: false, remainingFingers: 0)
        XCTAssertTrue(h.touches.isEmpty, "four-finger gesture must emit zero touch events (no click): \(h.touchPhases)")
    }

    func testTouchesCancelled() {
        let h = Harness()
        // Cancelled while began is still held: nothing on the wire.
        h.view.handleBegan([finger(1, 50, 50)], activeFingers: 1)
        h.view.handleEnded([finger(1, 50, 50)], cancelled: true, remainingFingers: 0)
        h.elapseHold()
        XCTAssertTrue(h.touches.isEmpty)

        // Cancelled after began was sent: the host sees `cancelled`, not `ended`.
        h.view.handleBegan([finger(2, 50, 50)], activeFingers: 1)
        h.elapseHold()
        h.view.handleEnded([finger(2, 60, 50)], cancelled: true, remainingFingers: 0)
        XCTAssertEqual(h.touchPhases, [.began, .cancelled])
    }

    func testSecondFingerAfterBeganCancelsTheStream() {
        let h = Harness()
        h.view.handleBegan([finger(1, 50, 50)], activeFingers: 1)
        h.elapseHold()
        h.view.handleBegan([finger(2, 90, 50)], activeFingers: 2)
        h.view.handleMoved([finger(1, 50, 90), finger(2, 90, 90)])
        h.view.handleEnded([finger(1, 50, 90), finger(2, 90, 90)], cancelled: false, remainingFingers: 0)
        XCTAssertEqual(h.touchPhases, [.began, .cancelled], "nothing after cancelled")
    }
}
