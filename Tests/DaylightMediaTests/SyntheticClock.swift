import Foundation
import os
@testable import DaylightMedia

/// A clock that only a test moves, so that nothing a test waits for depends
/// on how busy the machine is.
final class SyntheticClock: Sendable {
    private struct State {
        var now = ContinuousClock.now
        var looks = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func advance(by duration: Duration) {
        state.withLock { $0.now += duration }
    }

    /// The real waits of a receiver, by this clock. It looks at the clock
    /// often, to see soon that a test has moved it.
    var timing: MediaReceiver.Timing {
        var timing = MediaReceiver.Timing()
        timing.check = .milliseconds(5)
        timing.now = { [state] in
            state.withLock { state in
                state.looks += 1
                return state.now
            }
        }
        return timing
    }

    /// Returns once a receiver that has nothing else to do has looked at
    /// how its media is doing, from start to finish, since this was called.
    /// It looks at the clock each time it does, and the look that was under
    /// way may have begun before.
    func looked() async {
        let before = state.withLock(\.looks)
        while state.withLock(\.looks) < before + 3 { try? await Task.sleep(for: .milliseconds(1)) }
    }
}
