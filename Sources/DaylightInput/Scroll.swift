import Foundation

extension InputMessage {
    /// How much one notch of a mouse wheel scrolls.
    public static let scrollPerNotch: Int16 = 120
    /// How much one point of a precise scroll, such as a trackpad's,
    /// scrolls.
    public static let scrollPerPoint: Int16 = 3

    /// Scrolls up by `amount`, or down if it is negative.
    ///
    /// Amounts count ``scrollPerNotch`` for each notch of a wheel, or
    /// ``scrollPerPoint`` for each point of a precise scroll. The host
    /// scrolls by notches when an amount is a multiple of
    /// ``scrollPerNotch``, and keeps a precise scroll's remainder for the
    /// next one. An amount of zero throws ``InputMessageError/zero``.
    ///
    /// The host scrolls only while the pointer is over the picture of the
    /// Mac's display, as for ``button(_:pressed:)``.
    public static func scroll(vertically amount: Int16) throws(InputMessageError) -> InputMessage {
        guard amount != 0 else { throw .zero }
        return InputMessage(.verticalScroll) { fields in
            // The host requires the amount twice, then a reserved field.
            fields.appendBigEndian(amount)
            fields.appendBigEndian(amount)
            fields.appendZeros(2)
        }
    }

    /// Scrolls right by `amount`, or left if it is negative, in the units
    /// of ``scroll(vertically:)`` and only while the pointer is over the
    /// picture. An amount of zero throws ``InputMessageError/zero``.
    public static func scroll(horizontally amount: Int16) throws(InputMessageError) -> InputMessage {
        guard amount != 0 else { throw .zero }
        return InputMessage(.horizontalScroll) { $0.appendBigEndian(amount) }
    }
}
