import Foundation

/// Where the Mac's pointer is, as the Mac says on the control stream once
/// it has been asked with ``MediaMessage/pointerPlaces(wanted:)``.
///
///     0     version (1)
///     1     kind (5)
///     2     1 if the pointer is on the display in the picture, else 0
///     3..<5 how far across the picture it is, in 65,535ths
///     5..<7 how far down the picture it is, in 65,535ths
///
/// Integers are big-endian. Both distances are of the whole picture, with
/// any black beside the display in it, and are to the point that the
/// pointer clicks. They mean nothing while the pointer is on another
/// display. Bytes after these are for later versions. The README says when
/// a Mac sends one.
enum PointerPlace: Equatable, Sendable {
    /// On the display in the picture: `x` runs from 0 at the picture's left
    /// edge to 1 at its right, and `y` from 0 at its top to 1 at its bottom.
    case shown(x: Double, y: Double)
    /// On another of the Mac's displays, which the picture doesn't show.
    case elsewhere

    private static let kind: UInt8 = 5
    private static let size = 7

    /// Nil for any other message, and for one that no Mac sends. Neither
    /// may end a desktop.
    init?(_ message: Data) {
        guard message.count >= Self.size else { return nil }
        let (version, kind, isShown, across, down) = message.withUnsafeBytes {
            ($0[0], $0[1], $0[2], $0.bigEndian(UInt16.self, at: 3), $0.bigEndian(UInt16.self, at: 5))
        }
        guard version == MediaMessage.version, kind == Self.kind else { return nil }
        switch isShown {
        case 0: self = .elsewhere
        case 1: self = .shown(x: Double(across) / Double(UInt16.max), y: Double(down) / Double(UInt16.max))
        default: return nil
        }
    }
}
