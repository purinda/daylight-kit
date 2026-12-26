import DaylightDirect
import DaylightWire
import Foundation

/// One whole picture, compressed as the Mac sent it.
struct EncodedPicture: Equatable, Sendable {
    /// The picture as a stream of NAL units, each after a start code.
    let bytes: Data
    /// Its number, one more than that of the picture before. It wraps.
    let number: UInt32
    /// It can be shown without any picture before it.
    let isKeyframe: Bool
    /// When it was taken, by the Mac's clock.
    let ticks: UInt32
}

/// A picture whose packets are still coming.
///
/// The Mac puts eight bytes before the picture and cuts the whole into
/// packets, each full but the last:
///
///     0      1
///     1..<3  zero
///     3      2 for a keyframe, 1 for any other picture
///     4..<6  the bytes in the last packet, little-endian
///     6..<8  zero
///
/// It shares up to ``mostProtected`` packets evenly between as few blocks as
/// hold them, the first ones taking one more where they don't divide, and
/// adds parity to each. A larger picture has none, and fills each block but
/// the last.
struct ArrivingPicture {
    static let headerSize = 8
    /// The most blocks in a picture.
    static let mostBlocks = 4
    /// The most data packets in a picture that has parity.
    static let mostProtected = mostBlocks * BlockShape.mostProtected

    private let number: UInt32
    private let ticks: UInt32
    private let isProtected: Bool
    private var blocks: [PacketBlock?]
    /// The picture, once enough of it has come.
    private(set) var whole: EncodedPicture?
    /// An out-of-order picture may still be a keyframe until its first
    /// piece arrives or is repaired. Only assembly validates the header.
    private(set) var mayBeKeyframe = true

    /// Nothing of the picture that `packet` is part of.
    init(for packet: VideoPacket) {
        number = packet.picture
        ticks = packet.ticks
        isProtected = packet.shape.isProtected
        blocks = Array(repeating: nil, count: packet.blocks)
    }

    /// Takes one of the picture's packets. Returns how many others that let
    /// it rebuild, or nil if the packet added nothing.
    ///
    /// Fails if the packet doesn't belong with the others, or if together
    /// they aren't a picture. Nothing more can come of this picture then.
    mutating func insert(_ packet: VideoPacket, _ codec: VideoCodec) throws(WireError) -> Int? {
        guard packet.ticks == ticks, packet.blocks == blocks.count, packet.shape.isProtected == isProtected
        else { throw .malformed }
        guard whole == nil else { return nil }
        if blocks[packet.block] == nil { blocks[packet.block] = PacketBlock(for: packet) }
        guard let rebuilt = try blocks[packet.block]!.insert(packet) else { return nil }
        if packet.block == 0, packet.index == 0 || blocks[0]!.isWhole {
            mayBeKeyframe = blocks[0]!.withPacket(0) { $0[VideoPacket.headerSize + 3] == 2 }
        }
        guard blocks.allSatisfy({ $0?.isWhole == true }) else { return rebuilt }
        whole = try assemble(blocks.compactMap(\.self), codec)
        // Keeps their number, and lets go of what they held.
        blocks = Array(repeating: nil, count: blocks.count)
        return rebuilt
    }

    private func assemble(_ blocks: [PacketBlock], _ codec: VideoCodec) throws(WireError) -> EncodedPicture {
        let count = blocks.reduce(0) { $0 + $1.shape.data }
        guard blocks.map(\.shape.data) == Self.split(count, isProtected: isProtected) else { throw .malformed }
        let (header, first) = blocks[0].withPacket(0) {
            (Data($0[VideoPacket.headerSize..<VideoPacket.headerSize + Self.headerSize]), VideoPacket.place($0))
        }
        let last = Int(header[4]) | Int(header[5]) << 8
        guard header[0] == 1, header[1] == 0, header[2] == 0, header[3] == 1 || header[3] == 2,
              header[6] == 0, header[7] == 0,
              (1...VideoPacket.payloadSize).contains(last), count > 1 || last > Self.headerSize
        else { throw .malformed }
        // If the last packet came, rather than being rebuilt, it was no longer
        // than what is in it.
        let lastLength = VideoPacket.headerSize + last
        guard (blocks[blocks.count - 1].lastLength ?? lastLength) == lastLength else { throw .malformed }

        var bytes = Data(capacity: count * VideoPacket.payloadSize)
        var place = first, taken = 0
        for block in blocks {
            // Parity has places in the stream too, after its block's data.
            guard block.firstSequence == UInt16(truncatingIfNeeded: place) else { throw .malformed }
            for index in 0..<block.shape.data {
                let start = VideoPacket.headerSize + (taken == 0 ? Self.headerSize : 0)
                taken += 1
                let end = taken == count ? lastLength : VideoPacket.size
                let follows = block.withPacket(index) { packet in
                    guard VideoPacket.place(packet) == (place &+ UInt32(index)) & 0xFF_FFFF,
                          packet[end...].allSatisfy({ $0 == 0 }) else { return false }
                    bytes.append(contentsOf: packet[start..<end])
                    return true
                }
                guard follows else { throw .malformed }
            }
            place &+= UInt32(block.shape.count)
        }
        let isKeyframe = header[3] == 2
        guard PictureStart.fits(bytes, isKeyframe: isKeyframe, codec) else { throw .malformed }
        return EncodedPicture(bytes: bytes, number: number, isKeyframe: isKeyframe, ticks: ticks)
    }

    /// How many data packets each block has in a picture of `count`, or nil
    /// if no Mac sends such a picture.
    static func split(_ count: Int, isProtected: Bool) -> [Int]? {
        guard count > 0, isProtected == (count <= mostProtected) else { return nil }
        let most = isProtected ? BlockShape.mostProtected : BlockShape.mostUnprotected
        let blocks = (count + most - 1) / most
        guard blocks <= mostBlocks else { return nil }
        return (0..<blocks).map {
            isProtected ? count / blocks + ($0 < count % blocks ? 1 : 0) : min(most, count - $0 * most)
        }
    }
}
