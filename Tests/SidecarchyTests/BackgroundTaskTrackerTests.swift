import UIKit
import XCTest
@testable import Sidecarchy

@MainActor
final class BackgroundTaskTrackerTests: XCTestCase {
    func testStaleTimerFromEarlierCycleCannotEndNewerTask() {
        var nextID = 1
        var ended: [Int] = []
        var expirations: [Int: @MainActor @Sendable () -> Void] = [:]
        let tracker = BackgroundTaskTracker(
            begin: { _, expiration in
                defer { nextID += 1 }
                expirations[nextID] = expiration
                return UIBackgroundTaskIdentifier(rawValue: nextID)
            },
            end: { ended.append($0.rawValue) }
        )

        // Background #1, then straight back to the foreground.
        let first = tracker.begin(name: "flush")
        tracker.endAll()
        XCTAssertEqual(ended, [1])
        // Background #2.
        let second = tracker.begin(name: "flush")
        XCTAssertNotEqual(first, second)
        // Background #1's 3 s fallback fires late: it must not end background #2's task.
        tracker.end(first)
        XCTAssertEqual(ended, [1])
        XCTAssertEqual(tracker.live, [second])
        // #2's flush completes; its own timer and expiration later are no-ops.
        tracker.end(second)
        tracker.end(second)
        expirations[2]?()
        XCTAssertEqual(ended, [1, 2], "each task is ended exactly once")
        XCTAssertTrue(tracker.live.isEmpty)

        // An expiration handler ends exactly its own task.
        let third = tracker.begin(name: "flush")
        let fourth = tracker.begin(name: "flush")
        expirations[third.rawValue]?()
        XCTAssertEqual(ended, [1, 2, 3])
        XCTAssertEqual(tracker.live, [fourth])
        tracker.end(.invalid)
        XCTAssertEqual(ended, [1, 2, 3])
    }

    func testInvalidIdentifierIsNeverTracked() {
        var ended = 0
        let tracker = BackgroundTaskTracker(begin: { _, _ in .invalid }, end: { _ in ended += 1 })
        XCTAssertEqual(tracker.begin(name: "flush"), .invalid)
        XCTAssertTrue(tracker.live.isEmpty)
        tracker.endAll()
        XCTAssertEqual(ended, 0)
    }
}
