import Foundation
import Testing
@testable import DaylightMedia

@Suite struct MediaMessageTests {
    /// The bytes a Mac reads, written out by hand from the layout.
    @Test func asksForAKeyframe() {
        #expect(MediaMessage.keyframeRequest(newest: nil).bytes == Data([1, 1, 0, 0, 0, 0, 0]))
        #expect(MediaMessage.keyframeRequest(newest: 0).bytes == Data([1, 1, 1, 0, 0, 0, 0]))
        #expect(MediaMessage.keyframeRequest(newest: 0x1234_5678).bytes == Data([1, 1, 1, 0x12, 0x34, 0x56, 0x78]))
        #expect(MediaMessage.keyframeRequest(newest: .max).bytes == Data([1, 1, 1, 0xFF, 0xFF, 0xFF, 0xFF]))
    }

    @Test func reportsHowTheMediaIsArriving() {
        let path = PathMeasure.Reading(newest: 0x0102_0304, datagrams: 0x0506_0708, bytes: 0x090A_0B0C, queue: 0x0D0E,
                                       interval: 0x0F10)
        let report = ReceiverReport(path: path, skippedPictures: 0x1112_1314, rebuiltPackets: 0x1516_1718,
                                    concealedSound: 0x191A_1B1C)
        #expect(MediaMessage.report(report).bytes == Data([1, 2] + Array(1...0x1C)))
    }

    /// A queue or a wait too long for its field says the most the field
    /// can, not something small.
    @Test func aReportsTimesStopAtTheMostTheyCanSay() {
        let path = PathMeasure.Reading(newest: 0, datagrams: 0, bytes: 0, queue: 65_536, interval: 1_000_000)
        let report = ReceiverReport(path: path, skippedPictures: 0, rebuiltPackets: 0, concealedSound: 0)
        #expect(MediaMessage.report(report).bytes
            == Data([1, 2] + Array(repeating: 0, count: 12) + [0xFF, 0xFF, 0xFF, 0xFF] + Array(repeating: 0, count: 12)))
        var none = report
        none.path.queue = -1
        none.path.interval = -1
        #expect(MediaMessage.report(none).bytes == Data([1, 2] + Array(repeating: 0, count: 28)))
    }
}
