import DaylightDirect
import Foundation

/// Cuts pictures into packets as a Mac does, from the layout alone. It
/// shares no code with what it tests.
struct SyntheticVideo {
    static let size = 1136
    static let payload = 1104

    /// The next picture's number.
    var number: UInt32 = 1
    /// The next packet's place in the stream.
    var place: UInt32 = 0
    var ticks: UInt32 = 90_000

    /// How a test departs from what a Mac sends.
    struct Changes {
        /// Blocks of these many data packets.
        var split: [Int]?
        /// Alters a block's full-size data packets before parity is made.
        var data: ((_ block: Int, _ packets: inout [[UInt8]]) -> Void)?
        /// Adds this to where each block starts in the stream.
        var shift: [UInt32]?
        /// Written before the picture.
        var header: ((inout [UInt8]) -> Void)?
    }

    /// The packets of one picture, by block: its data and then its parity.
    mutating func packets(of picture: Data, isKeyframe: Bool, _ changes: Changes = Changes()) -> [[Data]] {
        let length = picture.count + 8
        let count = (length + Self.payload - 1) / Self.payload
        let last = length - (count - 1) * Self.payload
        var header: [UInt8] = [1, 0, 0, isKeyframe ? 2 : 1, UInt8(last & 0xFF), UInt8(last >> 8), 0, 0]
        changes.header?(&header)
        let bytes = header + picture
        let isProtected = count <= 848
        let split = changes.split ?? Self.split(count, isProtected)

        var blocks: [[Data]] = []
        var next = 0
        for (block, data) in split.enumerated() {
            let start = place &+ (changes.shift?[block] ?? 0)
            let percent = isProtected ? max(20, 200 / data) : 0
            let parity = (data * percent + 99) / 100
            // What is routed is written last. Parity is made with something
            // else there, which no one may read from a rebuilt packet.
            var pieces: [[UInt8]] = (0..<data).map { index in
                var packet = [UInt8](repeating: 0x77, count: 32)
                packet.replaceSubrange(16..<17, with: [0])
                packet.replaceSubrange(17..<20, with: Self.little(start &+ UInt32(index), 3))
                packet[24] = 1 | (index == 0 ? 4 : 0) | (index == data - 1 ? 2 : 0)
                packet.replaceSubrange(25..<27, with: [0, 0])
                let piece = bytes[min(next, bytes.count)..<min(next + Self.payload, bytes.count)]
                next += Self.payload
                return packet + piece + [UInt8](repeating: 0, count: Self.payload - piece.count)
            }
            changes.data?(block, &pieces)
            let all = pieces + (parity > 0 ? SyntheticParity.packets(for: pieces, count: parity) : [])
            blocks.append(all.enumerated().map { index, packet in
                var packet = packet
                packet.replaceSubrange(0..<2, with: [0x90, 96])
                packet.replaceSubrange(2..<4, with: Self.little(start &+ UInt32(index), 2).reversed())
                packet.replaceSubrange(4..<8, with: Self.little(ticks, 4).reversed())
                packet.replaceSubrange(8..<16, with: [UInt8](repeating: 0, count: 8))
                packet.replaceSubrange(20..<24, with: Self.little(number, 4))
                packet[27] = UInt8((split.count - 1) << 6 | block << 4)
                packet.replaceSubrange(28..<32, with: Self.little(UInt32(data << 22 | index << 12 | percent << 4), 4))
                let isLast = block == split.count - 1 && index == data - 1
                return Data(isLast ? packet.prefix(32 + last) : packet[...])
            })
            place &+= UInt32(data + parity)
        }
        number &+= 1
        ticks &+= 1500
        return blocks
    }

    static func split(_ count: Int, _ isProtected: Bool) -> [Int] {
        let most = isProtected ? 212 : 1023
        var left = count
        return stride(from: (count + most - 1) / most, to: 0, by: -1).map { blocks in
            let data = isProtected ? (left + blocks - 1) / blocks : min(most, left)
            left -= data
            return data
        }
    }

    private static func little(_ value: UInt32, _ bytes: Int) -> [UInt8] {
        (0..<bytes).map { UInt8(value >> (8 * UInt32($0)) & 0xFF) }
    }

    /// Made-up bytes in the form of a picture, `count` of them, that no
    /// decoder would take. None of them can be mistaken for a start code,
    /// and no two packets of them are the same.
    static func picture(_ count: Int, isKeyframe: Bool, _ codec: VideoCodec = .h264, seed: UInt64 = 1) -> Data {
        let start: [UInt8] = [0, 0, 0, 1]
        let units: [[UInt8]] = switch (codec, isKeyframe) {
        case (.h264, false): [[0x41]]
        case (.h264, true): [[0x67, 0x64, 0x33], [0x68, 0xEE, 0x3C], [0x65]]
        case (.hevc, false): [[0x02, 0x01]]
        case (.hevc, true): [[0x40, 0x01, 0x0C], [0x42, 0x01, 0x01], [0x44, 0x01, 0xC1], [0x26, 0x01]]
        }
        let head = units.flatMap { start + $0 }
        precondition(count > head.count, "Too short for a picture")
        var random = SeededGenerator(seed)
        // They repeat, but only after a prime number of them.
        let bytes = Data((0..<4093).map { _ in UInt8.random(in: 2 ... .max, using: &random) })
        var picture = Data(head)
        while picture.count < count { picture.append(bytes.prefix(count - picture.count)) }
        return picture
    }
}
