import DaylightWire
import Foundation

/// What this device tells the Mac about its media, on the control stream.
///
///     0     version (1)
///     1     kind
///     2...  the kind's own fields, big-endian
///
/// The Mac passes over versions and kinds it doesn't know, so nothing said
/// here can end a desktop.
enum MediaMessage: Equatable {
    /// Asks for a keyframe, since nothing else can be decoded.
    ///
    ///     2      1 if any picture has been seen, else 0
    ///     3..<7  `newest`, or zero
    ///
    /// `newest` is the number of the newest picture this device has seen
    /// any of, or one more than that of a picture its decoder couldn't
    /// decode, whichever is later. The Mac takes a keyframe it sent with
    /// that number or a later one for the answer, while it may still be on
    /// its way.
    case keyframeRequest(newest: UInt32?)

    private static let version: UInt8 = 1

    var bytes: Data {
        switch self {
        case .keyframeRequest(let newest):
            var writer = ByteWriter(capacity: 7)
            writer.append(Self.version)
            writer.append(1)
            writer.append(newest == nil ? 0 : 1)
            writer.appendBigEndian(newest ?? 0)
            return writer.data
        }
    }
}
