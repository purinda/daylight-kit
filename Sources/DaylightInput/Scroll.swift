import Foundation

extension InputMessage {
    /// How much one notch of a mouse wheel scrolls, in the host's units.
    static let scrollPerNotch = 120
    /// How much one point of a precise scroll, such as a trackpad's,
    /// scrolls, in the host's units.
    static let scrollPerPoint = 3

    /// Scrolls by `amount` of the host's units along `axis`: up or right, or
    /// down or left if it is negative. ``Scrolling`` chooses each amount.
    ///
    /// The host scrolls by notches when an amount is a multiple of
    /// ``scrollPerNotch``, and otherwise by points, at ``scrollPerPoint`` to
    /// the point, keeping a part of a point for the next amount. It refuses
    /// an amount of zero, so `amount` must not be zero.
    ///
    /// The host scrolls only while the pointer is over the picture of the
    /// Mac's display, as for ``button(_:pressed:)``.
    static func scroll(_ amount: Int16, along axis: ScrollAxis) -> InputMessage {
        precondition(amount != 0, "The host refuses a scroll of zero.")
        switch axis {
        case .vertical:
            return InputMessage(.verticalScroll) { fields in
                // The host requires the amount twice, then a reserved field.
                fields.appendBigEndian(amount)
                fields.appendBigEndian(amount)
                fields.appendZeros(2)
            }
        case .horizontal:
            return InputMessage(.horizontalScroll) { $0.appendBigEndian(amount) }
        }
    }
}
