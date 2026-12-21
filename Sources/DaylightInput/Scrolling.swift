import Foundation

/// Which way a scroll goes.
public enum ScrollAxis: Sendable, Hashable, CaseIterable {
    /// Up and down.
    case vertical
    /// Left and right.
    case horizontal
}

/// Turns scrolling into scroll messages for a Daylight host, and keeps what
/// is too small to send for the next scroll.
///
/// The host scrolls by notches when a message's amount is a multiple of
/// 120, as a notch of a mouse wheel sends, and otherwise by points, at 3 to
/// the point. So a scroll by points never sends a multiple of 120: 40
/// points go as 39 points and then 1, which the host scrolls as 40 points,
/// not as a notch.
///
/// Keep one for each connection, and give it every scroll in order. Each
/// scroll returns the messages to send, in order: none until a whole notch
/// or point has built up, and at most two.
public struct Scrolling: Sendable {
    /// The most notches one scroll sends either way: as many as one message
    /// holds.
    static let mostNotches = Int(Int16.max) / InputMessage.scrollPerNotch
    /// The most points one scroll sends either way: as many as one message
    /// holds.
    static let mostPoints = Int(Int16.max) / InputMessage.scrollPerPoint

    /// What has built up toward the next notch.
    private var notches = Remainder()
    /// What has built up toward the next point.
    private var points = Remainder()

    /// Scrolling with nothing built up.
    public init() {}

    /// Scrolls up or right by `count` notches of a mouse wheel, or down or
    /// left if it is negative.
    ///
    /// Sends whole notches only, and keeps the rest for the next scroll by
    /// notches along `axis`. A scroll of more than 273 notches either way
    /// sends 273, the most one message holds, and the rest is dropped. A
    /// count that is not finite is ignored.
    public mutating func scroll(notches count: Double, along axis: ScrollAxis) -> [InputMessage] {
        let whole = notches.take(count, along: axis, most: Self.mostNotches)
        guard whole != 0 else { return [] }
        return [InputMessage.scroll(Int16(whole * InputMessage.scrollPerNotch), along: axis)]
    }

    /// Scrolls up or right by `distance` points, as a trackpad or a finger
    /// scrolls, or down or left if it is negative.
    ///
    /// Sends whole points only, and keeps the rest for the next scroll by
    /// points along `axis`. A scroll of more than 10,922 points either way
    /// sends 10,922, the most one message holds, and the rest is dropped. A
    /// distance that is not finite is ignored.
    public mutating func scroll(points distance: Double, along axis: ScrollAxis) -> [InputMessage] {
        let whole = points.take(distance, along: axis, most: Self.mostPoints)
        guard whole != 0 else { return [] }
        let amount = whole * InputMessage.scrollPerPoint
        guard amount.isMultiple(of: InputMessage.scrollPerNotch) else {
            return [InputMessage.scroll(Int16(amount), along: axis)]
        }
        // The host would take this amount for notches, so send all but one
        // point, then that point.
        let point = amount.signum() * InputMessage.scrollPerPoint
        return [InputMessage.scroll(Int16(amount - point), along: axis), InputMessage.scroll(Int16(point), along: axis)]
    }
}

/// What has built up toward the next whole notch or point, for each axis:
/// less than one either way.
private struct Remainder: Sendable {
    private var vertical = 0.0
    private var horizontal = 0.0

    /// Adds `amount` along `axis`, and returns the whole units built up, at
    /// most `most` either way. Keeps what is left, unless more than `most`
    /// built up: then the rest is dropped. An amount that is not finite
    /// adds nothing.
    mutating func take(_ amount: Double, along axis: ScrollAxis, most: Int) -> Int {
        guard amount.isFinite else { return 0 }
        let total = (axis == .vertical ? vertical : horizontal) + amount
        let whole = total.rounded(.towardZero)
        let units: Int
        let left: Double
        if abs(whole) > Double(most) {
            units = whole < 0 ? -most : most
            left = 0
        } else {
            units = Int(whole)
            left = total - whole
        }
        if axis == .vertical { vertical = left } else { horizontal = left }
        return units
    }
}
