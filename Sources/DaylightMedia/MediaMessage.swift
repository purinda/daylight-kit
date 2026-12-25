import DaylightWire
import Foundation

/// What this device tells the Mac about its media, on the control stream.
/// What the Mac says there is laid out the same way: see ``PointerPlace``.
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
    /// Says what has come and how the path is doing, every tenth of a
    /// second. The Mac sets its bitrate by these, and lowers it when they
    /// stop.
    ///
    ///     2..<6    the newest sequence number of any datagram
    ///     6..<10   how many different datagrams have come
    ///     10..<14  how many bytes they had
    ///     14..<16  the standing queue, in milliseconds
    ///     16..<18  how long since the last report, in milliseconds
    ///     18..<22  pictures that were lost or came too late
    ///     22..<26  video packets rebuilt from parity
    ///     26..<30  packets of sound that were made up for
    ///
    /// The counts are of everything so far, and wrap. The two times stop at
    /// 65,535.
    case report(ReceiverReport)
    /// Asks the Mac to say where its pointer is, or to stop. The Mac answers
    /// with a ``PointerPlace``, and again as its pointer moves. One that
    /// can't passes over this, as it does over any kind it doesn't know.
    ///
    ///     2     1 to begin, 0 to stop
    case pointerPlaces(wanted: Bool)

    /// Before play only. A host that accepts replies with DesktopCursor.
    case localCursor

    static let version: UInt8 = 1

    var bytes: Data {
        switch self {
        case .keyframeRequest(let newest):
            var writer = ByteWriter(capacity: 7)
            writer.append(Self.version)
            writer.append(1)
            writer.append(newest == nil ? 0 : 1)
            writer.appendBigEndian(newest ?? 0)
            return writer.data
        case .report(let report):
            var writer = ByteWriter(capacity: 30)
            writer.append(Self.version)
            writer.append(2)
            writer.appendBigEndian(report.path.newest)
            writer.appendBigEndian(report.path.datagrams)
            writer.appendBigEndian(report.path.bytes)
            writer.appendBigEndian(UInt16(clamping: report.path.queue))
            writer.appendBigEndian(UInt16(clamping: report.path.interval))
            writer.appendBigEndian(report.skippedPictures)
            writer.appendBigEndian(report.rebuiltPackets)
            writer.appendBigEndian(report.concealedSound)
            return writer.data
        case .localCursor:
            return Data([Self.version, 6])
        case .pointerPlaces(let wanted):
            return Data([Self.version, 4, wanted ? 1 : 0])
        }
    }
}

/// What a report tells the Mac.
struct ReceiverReport: Equatable {
    /// What has come, and the standing queue.
    var path: PathMeasure.Reading
    /// Pictures so far that were lost, or came too late, between two that
    /// were whole. It wraps.
    var skippedPictures: UInt32
    /// Video packets so far that were rebuilt from parity. It wraps.
    var rebuiltPackets: UInt32
    /// Packets of sound so far that never came and were made up for. It
    /// wraps.
    var concealedSound: UInt32
}
