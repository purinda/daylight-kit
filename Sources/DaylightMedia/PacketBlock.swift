import DaylightWire
import Foundation

/// The packets of one block that have arrived.
///
/// All of the block's room is taken with its first packet, so a Mac can make
/// a device hold no more than a block of the largest shape: 1023 packets,
/// just over a megabyte.
struct PacketBlock {
    let shape: BlockShape
    /// The sequence of the first packet.
    let firstSequence: UInt16
    /// Every packet in order, ``VideoPacket/size`` bytes each. Those that
    /// haven't come are zeros, as is the rest of a short one.
    private var packets: Data
    /// 1 for each packet that hasn't come, and 0 for one that has.
    private var missing: [UInt8]
    private var arrived = 0
    /// The length of the last data packet, once it has come.
    private(set) var lastLength: Int?

    /// An empty block for `packet` and those that go with it.
    init(for packet: VideoPacket) {
        shape = packet.shape
        firstSequence = packet.firstSequence
        packets = Data(count: shape.count * VideoPacket.size)
        missing = [UInt8](repeating: 1, count: shape.count)
    }

    /// Every data packet is there, or has been rebuilt.
    var isWhole: Bool { arrived == shape.data }

    /// Takes a packet, and rebuilds the block's missing data once enough
    /// have come. Returns how many packets that rebuilt, or nil if this
    /// packet added nothing.
    ///
    /// Fails if the packet doesn't belong with the others, or isn't the same
    /// as the one it repeats, or if what was rebuilt isn't a piece of a
    /// picture. The block is no use after that.
    mutating func insert(_ packet: VideoPacket) throws(WireError) -> Int? {
        guard packet.shape == shape, packet.firstSequence == firstSequence else { throw .malformed }
        // Whatever else comes isn't needed.
        guard !isWhole else { return nil }
        let start = packet.index * VideoPacket.size
        let place = start..<start + packet.bytes.count
        let isLast = packet.index == shape.data - 1
        guard missing[packet.index] == 1 else {
            guard !isLast || lastLength == packet.bytes.count, packets[place] == packet.bytes else { throw .malformed }
            return nil
        }
        packets.replaceSubrange(place, with: packet.bytes)
        missing[packet.index] = 0
        arrived += 1
        if isLast { lastLength = packet.bytes.count }
        return isWhole ? try rebuild() : 0
    }

    private mutating func rebuild() throws(WireError) -> Int {
        let lost = (0..<shape.data).filter { missing[$0] == 1 }
        guard !lost.isEmpty else { return 0 }
        // Only parity can have made up the number, so there is some.
        guard Parity.rebuild(&packets, size: VideoPacket.size, data: shape.data, parity: shape.parity, missing: missing),
              lost.allSatisfy({ index in withPacket(index) { VideoPacket.isPiece($0, index, of: shape) } })
        else { throw .malformed }
        return lost.count
    }

    /// Reads one of the block's packets, at its full size.
    func withPacket<T>(_ index: Int, _ read: (UnsafeRawBufferPointer) -> T) -> T {
        packets.withUnsafeBytes {
            read(UnsafeRawBufferPointer(rebasing: $0[index * VideoPacket.size..<(index + 1) * VideoPacket.size]))
        }
    }
}
