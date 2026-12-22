import DaylightWire
import Foundation

/// How many packets of data and of parity make up a block. As many packets
/// as it has data, whichever they are, give back all its data.
struct BlockShape: Equatable {
    /// The most data packets that the Mac adds parity to in one block.
    static let mostProtected = 212
    /// The most data packets in a block without parity.
    static let mostUnprotected = 1023

    let data: Int
    let parity: Int

    var count: Int { data + parity }
    var isProtected: Bool { parity > 0 }

    /// Nil for a shape that no Mac sends. It gives a block no parity, or a
    /// fifth more, or for a small block enough to have two packets of it.
    init?(data: Int, percent: Int) {
        guard data > 0, percent == 0 || (data <= Self.mostProtected && percent == max(20, 200 / data))
        else { return nil }
        self.data = data
        parity = (data * percent + 99) / 100
    }
}

/// One packet of a picture: a piece of it, or parity for other pieces.
///
///     0        0x90
///     1        96
///     2..<4    sequence, big-endian
///     4..<8    when the picture was taken, by the Mac's clock, big-endian
///     8..<16   zero
///     16       zero
///     17..<20  place in the stream
///     20..<24  picture's number
///     24       1, and 4 on a block's first packet, and 2 on its last
///     25..<27  zero
///     27       number of blocks less one, in the top two bits, then this
///              block's index in two, then zeros
///     28..<32  the block's data packets in the top ten bits, then this
///              packet's index in ten, its percentage of parity in eight,
///              and four zeros
///     32...    1104 bytes, or fewer in the last piece of the picture
///
/// Bytes 17 to 31 are little-endian. The Mac makes parity from whole data
/// packets, header included, and then writes over the parity's own bytes 0
/// to 15, 20 to 23 and 27 to 31 so that it can be routed. A rebuilt packet
/// is therefore worth reading only in the rest: see ``isPiece(_:of:)``.
struct VideoPacket {
    static let headerSize = 32
    /// The bytes of a full packet. Only a picture's last piece is shorter.
    /// The Mac sends the most that fit a datagram in steps of sixteen.
    static let size = (MediaDatagram.longest - MediaDatagram.headerSize) / 16 * 16
    /// The bytes of the picture in a full packet.
    static let payloadSize = size - headerSize

    /// The picture's number. It wraps.
    let picture: UInt32
    let ticks: UInt32
    /// This packet's block in the picture, and how many blocks that has.
    let block: Int
    let blocks: Int
    let shape: BlockShape
    /// This packet in the block, whose parity follows its data.
    let index: Int
    /// The sequence of the block's first packet.
    let firstSequence: UInt16
    let bytes: Data

    init(_ bytes: Data) throws(WireError) {
        guard bytes.count > Self.headerSize else { throw .truncated }
        let packet: VideoPacket? = bytes.withUnsafeBytes { header in
            let place = header[27], counts = header.littleEndian(UInt32.self, at: 28)
            guard header[0] == 0x90, header[1] == 96, header[8..<16].allSatisfy({ $0 == 0 }),
                  place & 0xF == 0, counts & 0xF == 0,
                  let shape = BlockShape(data: Int(counts >> 22), percent: Int(counts >> 4 & 0xFF)) else { return nil }
            let index = Int(counts >> 12 & 0x3FF)
            let packet = VideoPacket(picture: header.littleEndian(UInt32.self, at: 20),
                                     ticks: header.bigEndian(UInt32.self, at: 4),
                                     block: Int(place >> 4 & 3), blocks: Int(place >> 6) + 1,
                                     shape: shape, index: index,
                                     firstSequence: header.bigEndian(UInt16.self, at: 2) &- UInt16(index), bytes: bytes)
            guard packet.block < packet.blocks, index < shape.count,
                  bytes.count == Self.size || (bytes.count < Self.size && packet.isLastPiece) else { return nil }
            // A piece's place in the stream starts with its own sequence.
            guard index >= shape.data || (Self.isPiece(header, index, of: shape)
                && header.littleEndian(UInt16.self, at: 17) == header.bigEndian(UInt16.self, at: 2)) else { return nil }
            return packet
        }
        guard let packet else { throw .malformed }
        self = packet
    }

    private init(picture: UInt32, ticks: UInt32, block: Int, blocks: Int, shape: BlockShape, index: Int,
                 firstSequence: UInt16, bytes: Data) {
        self.picture = picture
        self.ticks = ticks
        self.block = block
        self.blocks = blocks
        self.shape = shape
        self.index = index
        self.firstSequence = firstSequence
        self.bytes = bytes
    }

    /// The last data packet of the picture's last block.
    var isLastPiece: Bool { block == blocks - 1 && index == shape.data - 1 }

    /// Whether the bytes that parity can rebuild are those of data packet
    /// `index` in a block of `shape`, wherever it is in the stream.
    static func isPiece(_ packet: UnsafeRawBufferPointer, _ index: Int, of shape: BlockShape) -> Bool {
        packet[16] == 0 && packet[25] == 0 && packet[26] == 0
            && packet[24] == 1 | (index == 0 ? 4 : 0) | (index == shape.data - 1 ? 2 : 0)
    }

    /// The place in the stream of a data packet, in 24 bits.
    static func place(_ packet: UnsafeRawBufferPointer) -> UInt32 {
        UInt32(packet[17]) | UInt32(packet[18]) << 8 | UInt32(packet[19]) << 16
    }
}
