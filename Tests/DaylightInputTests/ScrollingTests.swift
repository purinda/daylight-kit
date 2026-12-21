import DaylightInput
import Foundation
import Testing

/// One scroll message as the host reads it: which way, and its amount in
/// the host's units.
private struct Sent: Equatable, CustomStringConvertible {
    let axis: ScrollAxis
    let amount: Int

    init(_ axis: ScrollAxis, _ amount: Int) {
        self.axis = axis
        self.amount = amount
    }

    /// Reads a scroll message the host accepts.
    init(_ message: InputMessage) {
        #expect(HostRules.accept(message.bytes), "\(message.bytes as NSData)")
        let bytes = [UInt8](message.bytes)
        axis = bytes[4] == 0x0A ? .vertical : .horizontal
        amount = Int(Int16(bitPattern: UInt16(bytes[8]) << 8 | UInt16(bytes[9])))
    }

    var description: String { "\(axis) \(amount)" }
}

/// What the host scrolls the Mac by for each scroll message, as its
/// `MacInput.swift` works it out, in the tests' own words: an amount that
/// is a multiple of 120 scrolls that many notches, at 120 to the notch, and
/// any other amount adds to what the host keeps and scrolls by its whole
/// points, at 3 to the point, keeping the rest. A horizontal amount scrolls
/// the other way on the Mac, so this counts it back: up and right count as
/// positive here, as they do for the kit.
private struct HostScrolling {
    /// Notches scrolled up and right.
    private(set) var notches = (up: 0, right: 0)
    /// Points scrolled up and right.
    private(set) var points = (up: 0, right: 0)
    /// What the host keeps toward its next point, in its own units, with a
    /// horizontal amount negated, as the host keeps it.
    private var kept = (x: 0, y: 0)

    mutating func take(_ messages: [InputMessage]) {
        for message in messages {
            let sent = Sent(message)
            let dx = sent.axis == .horizontal ? -sent.amount : 0
            let dy = sent.axis == .vertical ? sent.amount : 0
            if dx.isMultiple(of: 120), dy.isMultiple(of: 120) {
                notches.up += dy / 120
                notches.right -= dx / 120
            } else {
                kept.x += dx
                kept.y += dy
                points.up += kept.y / 3
                points.right -= kept.x / 3
                kept.x %= 3
                kept.y %= 3
            }
        }
    }
}

/// A fixed sequence of pseudo-random numbers, the same on every run.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Scrolling by notches and points.
struct ScrollingTests {
    private func sent(_ messages: [InputMessage]) -> [Sent] {
        messages.map(Sent.init)
    }

    @Test func matchesTheHostsOwnScrolls() {
        var scrolling = Scrolling()
        // One notch down, and one point to the right.
        #expect(scrolling.scroll(notches: -1, along: .vertical).map(\.bytes) == [Data(HostVectors.verticalScroll)])
        #expect(scrolling.scroll(points: 1, along: .horizontal).map(\.bytes) == [Data(HostVectors.horizontalScroll)])
    }

    @Test func sendsWholeNotchesAndKeepsTheRest() {
        var scrolling = Scrolling()
        #expect(scrolling.scroll(notches: 0.5, along: .vertical).isEmpty)
        #expect(sent(scrolling.scroll(notches: 0.75, along: .vertical)) == [Sent(.vertical, 120)])
        #expect(sent(scrolling.scroll(notches: 1.75, along: .vertical)) == [Sent(.vertical, 240)])
        #expect(scrolling.scroll(notches: -0.5, along: .vertical).isEmpty)
        #expect(sent(scrolling.scroll(notches: -2.5, along: .vertical)) == [Sent(.vertical, -360)])
        #expect(sent(scrolling.scroll(notches: 1, along: .horizontal)) == [Sent(.horizontal, 120)])
    }

    @Test func sendsWholePointsAndKeepsTheRest() {
        var scrolling = Scrolling()
        #expect(scrolling.scroll(points: 0.5, along: .horizontal).isEmpty)
        #expect(sent(scrolling.scroll(points: 0.75, along: .horizontal)) == [Sent(.horizontal, 3)])
        #expect(sent(scrolling.scroll(points: 2.75, along: .horizontal)) == [Sent(.horizontal, 9)])
        #expect(sent(scrolling.scroll(points: -1.25, along: .horizontal)) == [Sent(.horizontal, -3)])
        #expect(scrolling.scroll(points: 0.5, along: .horizontal).isEmpty)
        #expect(sent(scrolling.scroll(points: 0.75, along: .horizontal)) == [Sent(.horizontal, 3)])
    }

    @Test func neverSendsAScrollByPointsAsNotches() {
        // 40 points would be 120, which the host scrolls as a notch.
        var scrolling = Scrolling()
        #expect(sent(scrolling.scroll(points: 40, along: .vertical)) == [Sent(.vertical, 117), Sent(.vertical, 3)])
        #expect(sent(scrolling.scroll(points: -40, along: .horizontal))
                == [Sent(.horizontal, -117), Sent(.horizontal, -3)])
        #expect(sent(scrolling.scroll(points: 80.5, along: .vertical)) == [Sent(.vertical, 237), Sent(.vertical, 3)])
        #expect(sent(scrolling.scroll(points: 39.5, along: .vertical)) == [Sent(.vertical, 117), Sent(.vertical, 3)])
        #expect(sent(scrolling.scroll(points: 39, along: .vertical)) == [Sent(.vertical, 117)])
        #expect(sent(scrolling.scroll(points: 41, along: .vertical)) == [Sent(.vertical, 123)])
    }

    @Test func scrollsTheHostByEveryWholeNumberOfPoints() {
        // Each whole number of points one message can hold, either way.
        for axis in ScrollAxis.allCases {
            for points in -10922...10922 {
                var scrolling = Scrolling()
                var host = HostScrolling()
                let messages = scrolling.scroll(points: Double(points), along: axis)
                host.take(messages)
                let scrolled = axis == .vertical ? host.points.up : host.points.right
                let across = axis == .vertical ? host.points.right : host.points.up
                guard scrolled == points, across == 0, host.notches == (0, 0), messages.count <= 2,
                      messages.count == (points == 0 ? 0 : 1) || points.isMultiple(of: 40) else {
                    Issue.record("\(axis) \(points): \(sent(messages))")
                    return
                }
            }
        }
    }

    @Test func scrollsTheHostByEveryWholeNumberOfNotches() {
        for axis in ScrollAxis.allCases {
            for notches in -273...273 {
                var scrolling = Scrolling()
                var host = HostScrolling()
                host.take(scrolling.scroll(notches: Double(notches), along: axis))
                let scrolled = axis == .vertical ? host.notches.up : host.notches.right
                let across = axis == .vertical ? host.notches.right : host.notches.up
                #expect(scrolled == notches && across == 0 && host.points == (0, 0), "\(axis) \(notches)")
            }
        }
    }

    @Test func staysWithinAPointOrNotchOfWhatWasScrolled() {
        // Scrolls by eighths of a point or notch, which add up exactly, up
        // to 50 each way, along either axis.
        var random = SplitMix64(seed: 0x4461_796C_6967_6874)
        var scrolling = Scrolling()
        var host = HostScrolling()
        var asked = (notchesUp: 0.0, notchesRight: 0.0, pointsUp: 0.0, pointsRight: 0.0)
        for step in 0..<4000 {
            let amount = Double(Int.random(in: -400...400, using: &random)) / 8
            let byNotches = Bool.random(using: &random)
            let axis: ScrollAxis = Bool.random(using: &random) ? .vertical : .horizontal
            switch (byNotches, axis) {
            case (true, .vertical): asked.notchesUp += amount
            case (true, .horizontal): asked.notchesRight += amount
            case (false, .vertical): asked.pointsUp += amount
            case (false, .horizontal): asked.pointsRight += amount
            }
            host.take(byNotches ? scrolling.scroll(notches: amount, along: axis)
                                : scrolling.scroll(points: amount, along: axis))
            let behind = [asked.notchesUp - Double(host.notches.up), asked.notchesRight - Double(host.notches.right),
                          asked.pointsUp - Double(host.points.up), asked.pointsRight - Double(host.points.right)]
            guard behind.allSatisfy({ abs($0) < 1 }) else {
                Issue.record("step \(step): \(behind)")
                return
            }
        }
    }

    @Test func keepsWhatIsLeftForEachAxisAndEachUnitApart() {
        var scrolling = Scrolling()
        for axis in ScrollAxis.allCases {
            #expect(scrolling.scroll(points: 0.5, along: axis).isEmpty)
            #expect(scrolling.scroll(notches: 0.5, along: axis).isEmpty)
        }
        #expect(sent(scrolling.scroll(points: 0.5, along: .vertical)) == [Sent(.vertical, 3)])
        #expect(sent(scrolling.scroll(notches: 0.5, along: .horizontal)) == [Sent(.horizontal, 120)])
        #expect(sent(scrolling.scroll(notches: 0.5, along: .vertical)) == [Sent(.vertical, 120)])
        #expect(sent(scrolling.scroll(points: 0.5, along: .horizontal)) == [Sent(.horizontal, 3)])
    }

    @Test func sendsAtMostWhatOneMessageHolds() {
        var scrolling = Scrolling()
        #expect(sent(scrolling.scroll(notches: 273.75, along: .vertical)) == [Sent(.vertical, 32760)])
        #expect(sent(scrolling.scroll(notches: 0.25, along: .vertical)) == [Sent(.vertical, 120)])
        // Past the most, the rest is dropped, and nothing is kept.
        #expect(sent(scrolling.scroll(notches: 274.5, along: .vertical)) == [Sent(.vertical, 32760)])
        #expect(scrolling.scroll(notches: 0.75, along: .vertical).isEmpty)
        #expect(sent(scrolling.scroll(notches: -1e9, along: .horizontal)) == [Sent(.horizontal, -32760)])
        #expect(sent(scrolling.scroll(points: 10922.5, along: .vertical)) == [Sent(.vertical, 32766)])
        #expect(sent(scrolling.scroll(points: 0.5, along: .vertical)) == [Sent(.vertical, 3)])
        #expect(sent(scrolling.scroll(points: -10923.5, along: .horizontal)) == [Sent(.horizontal, -32766)])
        #expect(scrolling.scroll(points: -0.75, along: .horizontal).isEmpty)
        #expect(sent(scrolling.scroll(points: .greatestFiniteMagnitude, along: .vertical)) == [Sent(.vertical, 32766)])
        #expect(scrolling.scroll(points: 0.75, along: .vertical).isEmpty)
    }

    @Test func ignoresAScrollThatIsNotANumber() {
        var scrolling = Scrolling()
        #expect(scrolling.scroll(points: 0.5, along: .vertical).isEmpty)
        #expect(scrolling.scroll(notches: 0.5, along: .vertical).isEmpty)
        for amount in [Double.nan, .signalingNaN, .infinity, -.infinity] {
            #expect(scrolling.scroll(points: amount, along: .vertical).isEmpty)
            #expect(scrolling.scroll(notches: amount, along: .vertical).isEmpty)
        }
        // What was kept is still there.
        #expect(sent(scrolling.scroll(points: 0.5, along: .vertical)) == [Sent(.vertical, 3)])
        #expect(sent(scrolling.scroll(notches: 0.5, along: .vertical)) == [Sent(.vertical, 120)])
    }
}
