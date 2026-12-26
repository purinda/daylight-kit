import Foundation
import Testing
@testable import DaylightMedia

struct RecoveryTimingTests {
    @Test func onlyReportedOnRequestAndOnceForTheFirstUsablePicture() {
        let timing = RecoveryTiming()
        let start = ContinuousClock.now
        for packet in [Data(), Data([1, 8, 2]), Data([1, 8, 1, 0]), Data([2, 8, 1])] {
            timing.configure(packet)
            timing.requested(0, at: start)
            #expect(timing.decoded(1) { start } == nil)
        }
        timing.configure(Data([1, 8, 1]))
        timing.requested(0, at: start)
        timing.requested(1, at: start + .milliseconds(250))
        #expect(timing.decoded(.max) { start + .milliseconds(251) } == nil)
        #expect(timing.decoded(0) { start + .milliseconds(300) } == Data([1, 9, 1, 44]))
        #expect(timing.decoded(1) { start + .milliseconds(310) } == nil)
        timing.requested(2, at: start)
        timing.configure(Data([1, 8, 0]))
        #expect(timing.decoded(2) { start + .seconds(1) } == nil)
    }
}
