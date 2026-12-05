import XCTest
@testable import Sidecarchy

final class FrameMailboxTests: XCTestCase {
    func testEmptyTakeReturnsNil() {
        let box = FrameMailbox<Int>()
        XCTAssertNil(box.take())
        XCTAssertTrue(box.isEmpty)
        XCTAssertEqual(box.counters, .init())
    }

    func testDepositThenTake() {
        let box = FrameMailbox<Int>()
        XCTAssertFalse(box.deposit(1))
        XCTAssertEqual(box.take(), 1)
        XCTAssertNil(box.take(), "a frame is delivered once")
        XCTAssertEqual(box.counters, .init(deposited: 1, taken: 1, dropped: 0))
    }

    func testNewestFrameOverwritesStaleAndCountsDrop() {
        let box = FrameMailbox<Int>()
        XCTAssertFalse(box.deposit(1))
        XCTAssertTrue(box.deposit(2))
        XCTAssertTrue(box.deposit(3))
        XCTAssertEqual(box.take(), 3, "presentation always gets the latest decoded frame")
        XCTAssertNil(box.take())
        XCTAssertEqual(box.counters, .init(deposited: 3, taken: 1, dropped: 2))
        XCTAssertFalse(box.deposit(4), "slot was empty after take: no drop")
        XCTAssertEqual(box.counters.dropped, 2)
    }

    func testClearDoesNotCountAsDrop() {
        let box = FrameMailbox<Int>()
        box.deposit(1)
        box.clear()
        XCTAssertNil(box.take())
        XCTAssertEqual(box.counters.dropped, 0)
    }

    func testConcurrentProducerConsumerAccounting() {
        let box = FrameMailbox<Int>()
        let total = 10_000
        let taken = CallCounter()
        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            if worker == 0 {
                for i in 0..<total { box.deposit(i) }
            } else {
                for _ in 0..<total where box.take() != nil { taken.increment() }
            }
        }
        if box.take() != nil { taken.increment() }
        let c = box.counters
        XCTAssertEqual(c.deposited, UInt64(total))
        XCTAssertEqual(c.taken, UInt64(taken.count))
        XCTAssertEqual(c.taken + c.dropped, c.deposited, "every decoded frame is either presented or counted as dropped")
    }
}
