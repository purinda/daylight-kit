import Foundation

extension InputMessage {
    /// The sides an area may have: the host takes the last position on
    /// each side as a positive 16-bit value.
    static let sides = 2...32768

    /// Moves the Mac's pointer to (`x`, `y`) in an area `width` by `height`,
    /// such as the stream's frame in pixels. Positions count from the top
    /// left, from 0 to one less than each side.
    ///
    /// The host scales the area to the stream's frame, so the area's shape
    /// should match the frame's. Each side may be 2 to 32768. A position
    /// outside the area throws ``InputMessageError/outOfRange``.
    ///
    /// The host moves the pointer only to a position over the picture of
    /// the Mac's display, which has bars beside it when the display and the
    /// frame differ in shape. A position over a bar leaves the pointer where
    /// it is, and the host ignores buttons and scrolling until a position
    /// over the picture or a movement. While a button is held, the pointer
    /// follows any position, kept at the picture's edge.
    public static func pointerPosition(x: Int, y: Int, width: Int,
                                       height: Int) throws(InputMessageError) -> InputMessage {
        guard sides.contains(width), sides.contains(height), (0..<width).contains(x), (0..<height).contains(y)
        else { throw .outOfRange }
        return InputMessage(.pointerPosition) { fields in
            fields.appendBigEndian(Int16(x))
            fields.appendBigEndian(Int16(y))
            fields.appendZeros(2)
            // The host takes the last position on each side, not its length.
            fields.appendBigEndian(Int16(width - 1))
            fields.appendBigEndian(Int16(height - 1))
        }
    }

    /// Moves the Mac's pointer by `dx` to the right and `dy` down, in the
    /// Mac's points. The pointer stops at the edges of the Mac's display.
    /// A movement of zero throws ``InputMessageError/zero``.
    public static func pointerMovement(dx: Int16, dy: Int16) throws(InputMessageError) -> InputMessage {
        guard dx != 0 || dy != 0 else { throw .zero }
        return InputMessage(.pointerMovement) { fields in
            fields.appendBigEndian(dx)
            fields.appendBigEndian(dy)
        }
    }
}
