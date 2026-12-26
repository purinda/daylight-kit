import Foundation
import os

/// Optional measurements for a paired Mac running with host diagnostics.
/// Time from the first unanswered request to a decoded picture that catches
/// up with it. This includes late repairs. Retries don't reset the clock.
final class RecoveryTiming: Sendable {
    private struct State {
        var enabled = false
        var start: (time: ContinuousClock.Instant, frame: UInt32?)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func configure(_ data: Data) {
        guard data.count == 3, data.starts(with: [1, 8]), let flag = data.last, flag <= 1 else { return }
        state.withLock {
            $0.enabled = flag == 1
            if !$0.enabled { $0.start = nil }
        }
    }

    func requested(_ frame: UInt32?, at now: ContinuousClock.Instant) {
        state.withLock {
            guard $0.enabled, $0.start == nil else { return }
            $0.start = (now, frame)
        }
    }

    func decoded(_ frame: UInt32, now: () -> ContinuousClock.Instant) -> Data? {
        let start = state.withLock { state -> ContinuousClock.Instant? in
            guard let start = state.start else { return nil }
            if let floor = start.frame, floor.isNewer(than: frame) { return nil }
            state.start = nil
            return start.time
        }
        guard let start else { return nil }
        let elapsed = start.duration(to: now()) / .milliseconds(1)
        let ms = UInt16(clamping: Int(elapsed.rounded()))
        return Data([1, 9, UInt8(ms >> 8), UInt8(truncatingIfNeeded: ms)])
    }
}
