import DaylightWire
import Foundation

/// One datagram of a session's media.
///
///     0       version (1)
///     1       channel
///     2..<6   sequence, which counts every datagram on either channel
///     6..<10  the Mac's clock when it let the datagram go, in microseconds
///     10...   a packet of the channel's own kind
///
/// Integers are big-endian. Both counters wrap.
struct MediaDatagram {
    enum Channel: UInt8 {
        case video = 1
        case audio = 2
    }

    /// The most bytes a datagram has.
    static let longest = 1152
    static let headerSize = 10
    private static let version: UInt8 = 1

    let channel: Channel
    let sequence: UInt32
    let sent: UInt32
    /// The packet, whose indices start at zero.
    let packet: Data

    /// Fails for a version or a channel this kit doesn't know, and for a
    /// datagram with nothing in it.
    init(_ bytes: Data) throws(WireError) {
        guard bytes.count > Self.headerSize else { throw .truncated }
        guard bytes.count <= Self.longest else { throw .malformed }
        let (version, channel, sequence, sent) = bytes.withUnsafeBytes {
            ($0[0], Channel(rawValue: $0[1]), $0.bigEndian(UInt32.self, at: 2), $0.bigEndian(UInt32.self, at: 6))
        }
        guard version == Self.version, let channel else { throw .malformed }
        self.channel = channel
        self.sequence = sequence
        self.sent = sent
        packet = bytes.subdata(in: bytes.startIndex + Self.headerSize..<bytes.endIndex)
    }
}

/// Fields of a message whose length is already known to hold them. These
/// are read for every datagram, so nothing is copied on the way.
extension UnsafeRawBufferPointer {
    func bigEndian<T: FixedWidthInteger & BitwiseCopyable>(_: T.Type, at offset: Int) -> T {
        T(bigEndian: loadUnaligned(fromByteOffset: offset, as: T.self))
    }

    func littleEndian<T: FixedWidthInteger & BitwiseCopyable>(_: T.Type, at offset: Int) -> T {
        T(littleEndian: loadUnaligned(fromByteOffset: offset, as: T.self))
    }
}
