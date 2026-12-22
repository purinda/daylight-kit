import Foundation

/// What reaches this device and how long it took, measured for the reports
/// it sends the Mac, which sets its bitrate by them.
///
/// Every datagram says when the Mac let it go, by the Mac's clock. Taking
/// that from when it came gives its delay, out by however far the two
/// clocks are apart, which nobody knows. That stays the same, so only the
/// difference between two delays means anything. The standing queue is how
/// far the least delay since the last report is above the least of the
/// last ten seconds: what the path has added to its best.
///
/// One queue owns it.
struct PathMeasure {
    typealias Instant = ContinuousClock.Instant

    /// How many of the newest sequence numbers are remembered, to know a
    /// datagram that comes twice. One older than these is too late to
    /// count.
    static let remembered = 1024
    /// How far back the least delay is looked for.
    static let baseline = 10

    /// What a report says of the path.
    struct Reading: Equatable {
        /// The newest sequence number that has come, or zero if none has.
        var newest: UInt32
        /// How many different datagrams have come. It wraps.
        var datagrams: UInt32
        /// How many bytes they had, with their envelopes. It wraps.
        var bytes: UInt32
        /// The standing queue, in milliseconds.
        var queue: Int
        /// How long it has been since the last reading, in milliseconds.
        var interval: Int
    }

    /// Where the device's microseconds are counted from.
    private let origin: Instant
    /// The newest sequence number, counted on without wrapping.
    private var newest: Int64?
    /// The last sequence number to land in each place, counted on without
    /// wrapping.
    private var seen = [Int64](repeating: .min, count: remembered)
    private var datagrams: UInt32
    private var bytes: UInt32
    /// The first datagram's delay, which the others are measured from, so
    /// that they fit in a few minutes either way.
    private var first: UInt32?
    /// The least delay in each second that had any, for the last ten.
    private var leastBySecond: [(second: Int64, delay: Int32)] = []
    private var leastSinceRead: Int32?
    private var read: Instant

    /// Only tests start the counts anywhere but zero.
    init(at now: Instant, datagrams: UInt32 = 0, bytes: UInt32 = 0) {
        origin = now
        read = now
        self.datagrams = datagrams
        self.bytes = bytes
    }

    /// A datagram came, numbered `sequence` and `length` bytes long with its
    /// envelope, which the Mac let go at `sent` by its own clock, in
    /// microseconds.
    mutating func received(sequence: UInt32, sent: UInt32, length: Int, at now: Instant) {
        let number = newest.map { $0 + Int64(Int32(bitPattern: sequence &- UInt32(truncatingIfNeeded: $0))) }
            ?? Int64(sequence)
        if let newest, number <= newest - Int64(Self.remembered) { return }
        let place = Int(number & Int64(Self.remembered - 1))
        guard seen[place] != number else { return }
        seen[place] = number
        newest = max(newest ?? number, number)
        datagrams &+= 1
        bytes &+= UInt32(truncatingIfNeeded: length)

        let microseconds = Self.microseconds(from: origin, to: now)
        let apart = UInt32(truncatingIfNeeded: microseconds) &- sent
        let first = first ?? apart
        self.first = first
        let delay = Int32(bitPattern: apart &- first)
        leastSinceRead = min(leastSinceRead ?? delay, delay)
        let second = microseconds / 1_000_000
        if let last = leastBySecond.last, last.second == second {
            leastBySecond[leastBySecond.count - 1].delay = min(last.delay, delay)
        } else {
            leastBySecond.removeAll { $0.second + Int64(Self.baseline) <= second }
            leastBySecond.append((second, delay))
        }
    }

    /// What has come so far, and the standing queue since the last reading.
    mutating func reading(at now: Instant) -> Reading {
        var queue = 0
        if let leastSinceRead, let least = leastBySecond.map(\.delay).min() {
            queue = (Int(leastSinceRead) - Int(least) + 500) / 1000
        }
        let interval = Self.microseconds(from: read, to: now) / 1000
        leastSinceRead = nil
        read = now
        return Reading(newest: UInt32(truncatingIfNeeded: newest ?? 0), datagrams: datagrams, bytes: bytes,
                       queue: queue, interval: Int(max(0, interval)))
    }

    private static func microseconds(from start: Instant, to end: Instant) -> Int64 {
        let (seconds, attoseconds) = start.duration(to: end).components
        return seconds * 1_000_000 + attoseconds / 1_000_000_000_000
    }
}
