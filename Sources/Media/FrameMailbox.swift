import Foundation

/// Single-slot "latest decoded frame" mailbox between the decoder and the display.
///
/// The decoder never waits on presentation: depositing over an untaken frame replaces it and counts
/// the stale frame as dropped. Only *decoded* frames are ever dropped here; compressed access units
/// are always decoded so the reference chain stays intact.
final class FrameMailbox<Frame>: @unchecked Sendable {
    struct Counters: Equatable, Sendable {
        var deposited: UInt64 = 0
        var taken: UInt64 = 0
        /// Decoded frames replaced before the display took them.
        var dropped: UInt64 = 0
    }

    private let lock = NSLock()
    private var slot: Frame?
    private var _counters = Counters()

    init() {}

    /// Stores `frame`, replacing any untaken frame. Returns true if a stale frame was dropped.
    @discardableResult
    func deposit(_ frame: Frame) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let replaced = slot != nil
        if replaced { _counters.dropped += 1 }
        slot = frame
        _counters.deposited += 1
        return replaced
    }

    /// Removes and returns the newest frame, if any.
    func take() -> Frame? {
        lock.lock()
        defer { lock.unlock() }
        guard let frame = slot else { return nil }
        slot = nil
        _counters.taken += 1
        return frame
    }

    /// Empties the slot without counting a drop (e.g. on session reset).
    func clear() {
        lock.lock()
        slot = nil
        lock.unlock()
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return slot == nil
    }

    var counters: Counters {
        lock.lock()
        defer { lock.unlock() }
        return _counters
    }
}
