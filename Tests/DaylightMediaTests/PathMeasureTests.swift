import Foundation
import Testing
@testable import DaylightMedia

/// The measure against made-up arrival times.
@Suite struct PathMeasureTests {
    /// A path from a Mac whose clock is `ahead` of this device's by an
    /// amount that only the test knows. Times are in microseconds from when
    /// the measure began.
    private struct Path {
        let start = ContinuousClock.now
        var measure: PathMeasure
        var ahead: UInt32
        /// The next sequence number, for tests that don't mind which.
        var next: UInt32 = 0

        init(ahead: UInt32 = 0x1234_5678, datagrams: UInt32 = 0, bytes: UInt32 = 0) {
            measure = PathMeasure(at: start, datagrams: datagrams, bytes: bytes)
            self.ahead = ahead
        }

        /// A datagram that the Mac let go at `sent` comes `delay` later.
        mutating func arrive(_ sequence: UInt32? = nil, sent: Int64, delay: Int64 = 20_000, length: Int = 1000) {
            let sequence = sequence ?? next
            next = sequence &+ 1
            measure.received(sequence: sequence, sent: UInt32(truncatingIfNeeded: sent) &+ ahead, length: length,
                             at: start + .microseconds(sent + delay))
        }

        /// Datagrams every ten milliseconds from `first` up to `end`, each
        /// `delay` on the way.
        mutating func stream(from first: Int64, to end: Int64, delay: Int64) {
            for sent in stride(from: first, to: end, by: 10_000) { arrive(sent: sent, delay: delay) }
        }

        mutating func reading(at time: Int64) -> PathMeasure.Reading {
            measure.reading(at: start + .microseconds(time))
        }
    }

    @Test func countsEachDatagramOnceWithItsBytes() {
        var path = Path()
        path.arrive(1, sent: 0, length: 100)
        path.arrive(2, sent: 1000, length: 200)
        path.arrive(3, sent: 2000, length: 1152)
        path.arrive(2, sent: 1000, length: 200)
        path.arrive(3, sent: 2000, length: 1152)
        #expect(path.reading(at: 100_000) == .init(newest: 3, datagrams: 3, bytes: 1452, queue: 0, interval: 100))
    }

    @Test func saysNothingHasComeBeforeAnyDoes() {
        var path = Path()
        #expect(path.reading(at: 100_000) == .init(newest: 0, datagrams: 0, bytes: 0, queue: 0, interval: 100))
        #expect(path.reading(at: 350_000) == .init(newest: 0, datagrams: 0, bytes: 0, queue: 0, interval: 250))
    }

    /// The Mac sees what was lost from the newest number and the count.
    @Test func countsDatagramsThatComeOutOfOrderAndNotThoseThatAreLost() {
        var path = Path()
        for sequence in [7, 5, 6, 9, 3] as [UInt32] { path.arrive(sequence, sent: Int64(sequence) * 1000, length: 10) }
        #expect(path.reading(at: 100_000) == .init(newest: 9, datagrams: 5, bytes: 50, queue: 0, interval: 100))
        // The ones that were late come after all, one of them twice.
        for sequence in [4, 8, 4] as [UInt32] { path.arrive(sequence, sent: Int64(sequence) * 1000, length: 10) }
        #expect(path.reading(at: 200_000) == .init(newest: 9, datagrams: 7, bytes: 70, queue: 0, interval: 100))
    }

    @Test func leavesOutADatagramTooOldToTellFromOneThatCameBefore() {
        var path = Path()
        path.arrive(1500, sent: 0, length: 10)
        path.arrive(3000, sent: 1000, length: 10)
        // 1024 behind the newest is too late, and 1023 is not.
        path.arrive(1976, sent: 2000, length: 10)
        #expect(path.reading(at: 100_000).datagrams == 2)
        path.arrive(1977, sent: 3000, length: 10)
        #expect(path.reading(at: 200_000).datagrams == 3)
        // One that came long ago isn't counted again, though another has
        // taken its place in what is remembered.
        path.arrive(2524, sent: 4000, length: 10)
        path.arrive(1500, sent: 0, length: 10)
        path.arrive(2524, sent: 4000, length: 10)
        #expect(path.reading(at: 300_000) == .init(newest: 3000, datagrams: 4, bytes: 40, queue: 0, interval: 100))
    }

    @Test func followsASequenceThatWraps() {
        var path = Path()
        for sequence in [0xFFFF_FFFE, 0xFFFF_FFFF, 0, 1] as [UInt32] { path.arrive(sequence, sent: 0, length: 10) }
        #expect(path.reading(at: 100_000) == .init(newest: 1, datagrams: 4, bytes: 40, queue: 0, interval: 100))
        // Those from before it wrapped are still known, and one that is
        // late from before it wrapped is not taken for the newest.
        for sequence in [0xFFFF_FFFF, 0, 0xFFFF_FFFD] as [UInt32] { path.arrive(sequence, sent: 0, length: 10) }
        #expect(path.reading(at: 200_000) == .init(newest: 1, datagrams: 5, bytes: 50, queue: 0, interval: 100))

        // A whole turn of the counter later, the same numbers are new.
        var long = Path()
        long.arrive(5, sent: 0, length: 10)
        for sequence in stride(from: UInt32(1000), through: .max - 1000, by: 1 << 20) { long.arrive(sequence, sent: 0, length: 10) }
        long.arrive(.max, sent: 0, length: 10)
        long.arrive(5, sent: 0, length: 10)
        let reading = long.reading(at: 100_000)
        #expect(reading.newest == 5)
        #expect(reading.datagrams == 4096 + 3)
    }

    @Test func itsCountsWrap() {
        var path = Path(datagrams: .max, bytes: .max - 99)
        path.arrive(1, sent: 0, length: 200)
        #expect(path.reading(at: 100_000) == .init(newest: 1, datagrams: 0, bytes: 100, queue: 0, interval: 100))
    }

    @Test func measuresAQueueThatBuildsAndDrains() {
        var path = Path()
        // A second at the path's best, whatever the two clocks say.
        path.stream(from: 0, to: 1_000_000, delay: 20_000)
        #expect(path.reading(at: 1_000_000).queue == 0)
        // It builds: each datagram waits behind more than the last.
        var queues: [Int] = []
        for report in Int64(0)..<4 {
            let from = 1_000_000 + report * 100_000
            for sent in stride(from: from, to: from + 100_000, by: 10_000) {
                path.arrive(sent: sent, delay: 20_000 + (sent - 1_000_000) / 10)
            }
            queues.append(path.reading(at: from + 100_000).queue)
        }
        // The least delay of each tenth of a second is its first.
        #expect(queues == [0, 10, 20, 30])
        // It stands.
        path.stream(from: 1_400_000, to: 1_500_000, delay: 60_000)
        #expect(path.reading(at: 1_500_000).queue == 40)
        // It drains.
        path.stream(from: 1_500_000, to: 1_600_000, delay: 35_400)
        #expect(path.reading(at: 1_600_000).queue == 15)
        path.stream(from: 1_600_000, to: 1_700_000, delay: 20_600)
        #expect(path.reading(at: 1_700_000).queue == 1)
        path.stream(from: 1_700_000, to: 1_800_000, delay: 20_400)
        #expect(path.reading(at: 1_800_000).queue == 0)
    }

    /// One slow datagram among quick ones is not a queue.
    @Test func takesTheLeastDelaySinceTheLastReading() {
        var path = Path()
        path.stream(from: 0, to: 100_000, delay: 20_000)
        _ = path.reading(at: 100_000)
        path.arrive(sent: 100_000, delay: 90_000)
        path.arrive(sent: 110_000, delay: 25_000)
        path.arrive(sent: 120_000, delay: 70_000)
        #expect(path.reading(at: 200_000).queue == 5)
        // And none at all is none.
        #expect(path.reading(at: 300_000).queue == 0)
        // A quicker datagram than any before becomes the best.
        path.arrive(sent: 300_000, delay: 12_000)
        #expect(path.reading(at: 400_000).queue == 0)
        path.arrive(sent: 400_000, delay: 20_000)
        #expect(path.reading(at: 500_000).queue == 8)
    }

    /// A path that has become slower for good is not a queue for ever.
    @Test func forgetsThePathsBestAfterTenSeconds() {
        var path = Path()
        path.stream(from: 0, to: 1_000_000, delay: 20_000)
        _ = path.reading(at: 1_000_000)
        for second in Int64(1)..<12 {
            path.stream(from: second * 1_000_000, to: (second + 1) * 1_000_000, delay: 50_000)
            // The first second is ten back until the tenth has passed.
            #expect(path.reading(at: (second + 1) * 1_000_000).queue == (second < 10 ? 30 : 0), "second \(second)")
        }
    }

    @Test func followsAMacsClockThatWraps() {
        // The Mac's clock passes its end 50 ms in.
        var path = Path(ahead: .max - 50_000)
        path.stream(from: 0, to: 100_000, delay: 20_000)
        #expect(path.reading(at: 100_000).queue == 0)
        path.stream(from: 100_000, to: 200_000, delay: 45_000)
        #expect(path.reading(at: 200_000).queue == 25)
        path.stream(from: 200_000, to: 300_000, delay: 20_000)
        #expect(path.reading(at: 300_000).queue == 0)
    }

    @Test func followsThisDevicesClockWhenItWraps() {
        // This device's microseconds pass the end of 32 bits 71 minutes and
        // 35 seconds in.
        let end = Int64(UInt32.max) + 1
        var path = Path()
        path.stream(from: end - 500_000, to: end - 100_000, delay: 20_000)
        #expect(path.reading(at: end - 100_000).queue == 0)
        path.stream(from: end - 100_000, to: end + 100_000, delay: 20_000)
        #expect(path.reading(at: end + 100_000).queue == 0)
        path.stream(from: end + 100_000, to: end + 200_000, delay: 52_000)
        #expect(path.reading(at: end + 200_000).queue == 32)
        // The first datagram came before a delay that long could be told
        // from one that wrapped, and the measure still holds.
        #expect(path.reading(at: end + 300_000) == .init(newest: path.next &- 1, datagrams: path.next, bytes: path.next * 1000,
                                                         queue: 0, interval: 100))
    }
}
