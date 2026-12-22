import DaylightDirect
import DaylightWire
import Foundation
import Testing
@testable import DaylightMedia

@Suite struct PictureStreamTests {
    /// A picture, and the packets a Mac would send it in.
    private struct Sent {
        let picture: EncodedPicture
        let blocks: [[Data]]
        var packets: [Data] { blocks.flatMap(\.self) }
    }

    /// Makes the next pictures of a stream, the first a keyframe.
    private struct Mac {
        var video = SyntheticVideo()
        var codec = VideoCodec.h264

        mutating func send(_ count: Int = 3000, isKeyframe: Bool = false,
                           _ changes: SyntheticVideo.Changes = .init()) -> Sent {
            let bytes = SyntheticVideo.picture(count, isKeyframe: isKeyframe, codec, seed: UInt64(video.number))
            let picture = EncodedPicture(bytes: bytes, number: video.number, isKeyframe: isKeyframe, ticks: video.ticks)
            return Sent(picture: picture, blocks: video.packets(of: bytes, isKeyframe: isKeyframe, changes))
        }

        mutating func start(_ count: Int = 3000) -> Sent { send(count, isKeyframe: true) }
    }

    /// Everything that comes of `packets`, none of which may be refused.
    private func pictures(from packets: some Sequence<Data>, _ stream: inout PictureStream) throws -> [EncodedPicture] {
        try packets.flatMap { try stream.receive($0) }
    }

    // MARK: Whole pictures

    /// The most and the least that fill as many packets as this. A picture
    /// gets another block, or loses its parity, between some of them.
    private static let sizes: [Int] = [1, 2, 212, 213, 424, 425, 848, 849, 1023, 1024, 2046, 2047].flatMap { packets in
        [packets * 1104 - 8, max(16, packets * 1104 - 8 - 1103)]
    }

    @Test(arguments: sizes) func putsAPictureTogether(_ count: Int) throws {
        var mac = Mac()
        let sent = [mac.start(max(count, 24)), mac.send(count > 2000 ? 16 : count)]
        var stream = PictureStream(codec: .h264)
        #expect(try pictures(from: sent.flatMap(\.packets), &stream) == sent.map(\.picture))
        #expect(stream.rebuiltPackets == 0 && stream.skippedPictures == 0 && !stream.needsKeyframe)
        #expect(stream.arriving.isEmpty)
    }

    @Test func putsAnHEVCPictureTogether() throws {
        var mac = Mac(codec: .hevc)
        let sent = [mac.start(), mac.send(), mac.send(50)]
        var stream = PictureStream(codec: .hevc)
        #expect(try pictures(from: sent.flatMap(\.packets), &stream) == sent.map(\.picture))
    }

    // MARK: Loss

    /// Three blocks, each losing as many packets as it has parity: its
    /// first, its last, and any others.
    @Test func repairsEveryBlockThatLostAsMuchAsItsParity() throws {
        var mac = Mac()
        let sent = mac.start(500 * 1104 - 8)
        #expect(sent.blocks.map(\.count) == [167 + 34, 167 + 34, 166 + 34])
        var random = SeededGenerator(4)
        for _ in 0..<3 {
            var stream = PictureStream(codec: .h264)
            let left = sent.blocks.flatMap { block in
                let data = block.count - 34
                let lost = Set([0, data - 1] + (1..<data - 1).shuffled(using: &random).prefix(32))
                return block.enumerated().filter { !lost.contains($0.offset) }.map(\.element)
            }
            #expect(try pictures(from: left.shuffled(using: &random), &stream) == [sent.picture])
            #expect(stream.rebuiltPackets == 3 * 34)
        }
    }

    @Test func givesUpAPictureThatLostMoreThanItsParity() throws {
        var mac = Mac()
        var stream = PictureStream(codec: .h264)
        // Three packets of data and two of parity.
        let first = mac.start(), broken = mac.send(), others = (0..<4).map { _ in mac.send() }
        #expect(first.blocks.map(\.count) == [5])
        #expect(try pictures(from: first.packets, &stream) == [first.picture])
        #expect(try pictures(from: broken.packets.dropFirst(3), &stream) == [])
        // The two after it wait, in case the rest of it is only late.
        #expect(try pictures(from: others[0].packets + others[1].packets, &stream) == [])
        #expect(!stream.needsKeyframe)
        // The third shows that it isn't, so nothing helps until a keyframe.
        #expect(try pictures(from: others[2].packets, &stream) == [])
        #expect(stream.needsKeyframe)
        #expect(try pictures(from: broken.packets + others[3].packets, &stream) == [])
        let keyframe = mac.start()
        #expect(try pictures(from: keyframe.packets, &stream) == [keyframe.picture])
        #expect(!stream.needsKeyframe && stream.skippedPictures == 5 && stream.rebuiltPackets == 0)
    }

    /// Without parity, any packet lost is a picture lost.
    @Test func givesUpALargePictureThatLostOnePacket() throws {
        var mac = Mac()
        var stream = PictureStream(codec: .h264)
        let large = mac.start(849 * 1104 - 8)
        #expect(large.blocks.map(\.count) == [849])
        #expect(try pictures(from: large.packets.dropFirst(), &stream) == [])
        #expect(try pictures(from: large.packets.prefix(1), &stream) == [large.picture])
        #expect(stream.rebuiltPackets == 0)
    }

    // MARK: Order

    @Test func putsPicturesBackInOrder() throws {
        var random = SeededGenerator(5)
        for _ in 0..<50 {
            var mac = Mac()
            var stream = PictureStream(codec: .h264)
            let first = mac.start(), rest = (0..<3).map { mac.send(1000 * ($0 + 1)) }
            #expect(try pictures(from: first.packets, &stream) == [first.picture])
            let packets = rest.flatMap(\.packets).shuffled(using: &random)
            #expect(try pictures(from: packets, &stream) == rest.map(\.picture))
            #expect(stream.skippedPictures == 0)
        }
    }

    /// A keyframe needs nothing before it, so it doesn't wait.
    @Test func passesOnAKeyframeAheadOfWhatItReplaces() throws {
        var mac = Mac()
        var stream = PictureStream(codec: .h264)
        let first = mac.start(), late = mac.send(), keyframe = mac.start(), next = mac.send()
        #expect(try pictures(from: first.packets + late.packets.prefix(1) + next.packets, &stream) == [first.picture])
        #expect(try pictures(from: keyframe.packets, &stream) == [keyframe.picture, next.picture])
        #expect(try pictures(from: late.packets, &stream) == [])
        #expect(stream.skippedPictures == 1 && stream.arriving.isEmpty)
    }

    @Test func waitsForTheFirstKeyframe() throws {
        var mac = Mac()
        var stream = PictureStream(codec: .h264)
        let early = [mac.send(), mac.send()], keyframe = mac.start()
        #expect(try pictures(from: early.flatMap(\.packets), &stream) == [])
        #expect(stream.needsKeyframe)
        #expect(try pictures(from: keyframe.packets, &stream) == [keyframe.picture])
        // Those before the first one were never due.
        #expect(stream.skippedPictures == 0)
    }

    @Test func takesNoNoticeOfRepeats() throws {
        var mac = Mac()
        var stream = PictureStream(codec: .h264)
        let sent = [mac.start(), mac.send(), mac.send(900)]
        let twice = sent.flatMap(\.packets).flatMap { [$0, $0] } + sent.flatMap(\.packets)
        #expect(try pictures(from: twice, &stream) == sent.map(\.picture))
        #expect(stream.rebuiltPackets == 0)
    }

    /// The picture's number, the packet's sequence and its place all wrap,
    /// each within a picture and between two.
    @Test(arguments: [0xFFFF - 6, 0xFF_FFFF - 6, 0xFFFF_FFFF - 6] as [UInt32]) func countsPastEveryWrap(_ place: UInt32) throws {
        var random = SeededGenerator(6)
        var mac = Mac(video: SyntheticVideo(number: .max - 1, place: place, ticks: .max - 2000))
        var stream = PictureStream(codec: .h264)
        let sent = [mac.start()] + (0..<5).map { _ in mac.send() }
        #expect(sent.map(\.picture.number) == [.max - 1, .max, 0, 1, 2, 3])
        #expect(try pictures(from: sent[0].packets, &stream) == [sent[0].picture])
        for pair in [sent[1...2], sent[3...4]] {
            // Two of each five lost, and the rest in any order.
            let left = pair.flatMap { $0.packets.dropFirst(2) }.shuffled(using: &random)
            #expect(try pictures(from: left, &stream) == pair.map(\.picture))
        }
        #expect(stream.rebuiltPackets == 8 && stream.skippedPictures == 0)
        // A gap past the wrap is still a gap.
        mac.video.number = 9
        #expect(try pictures(from: mac.send().packets, &stream) == [])
        #expect(stream.needsKeyframe)
    }

    // MARK: Packets no Mac sends

    /// Each changes one field of a picture's second packet, except where it
    /// says otherwise.
    @Test(arguments: [
        (0, 0x80), (1, 97), (8, 1), (15, 1), (16, 1), (17, 9), (18, 1), (24, 5), (24, 3), (24, 0), (25, 1), (26, 1),
        (27, 0x01), (27, 0x10), (28, 1), (28, 0x10), (29, 0x54), (30, 0x40), (30, 0),
    ] as [(Int, UInt8)]) func refusesAPacketNoMacSends(_ index: Int, _ value: UInt8) throws {
        var mac = Mac()
        var packet = mac.start().packets[1]
        #expect(try VideoPacket(packet).index == 1)
        packet[index] = value
        #expect(throws: WireError.malformed) { try VideoPacket(packet) }
    }

    @Test func refusesAPacketOfTheWrongLength() throws {
        var mac = Mac()
        let packets = mac.start().packets
        for length in [0, 1, 31, 32] {
            #expect(throws: WireError.truncated) { try VideoPacket(packets[0].prefix(length)) }
        }
        #expect(throws: WireError.malformed) { try VideoPacket(packets[0].dropLast()) }
        #expect(throws: WireError.malformed) { try VideoPacket(packets[0] + [0]) }
        #expect(throws: WireError.malformed) { try VideoPacket(packets[4].dropLast()) }
        // Only the last piece may be short.
        #expect(try VideoPacket(packets[2]).bytes.count < VideoPacket.size)
        // A slice is read from its own start.
        #expect(try VideoPacket((Data([1, 2, 3]) + packets[1]).dropFirst(3)).index == 1)
    }

    /// Every shape a block can claim is one that a Mac sends, so a block's
    /// room has a limit.
    @Test func allowsOnlyTheShapesAMacSends() {
        for data in 0...1023 {
            let allowed = (0...255).filter { BlockShape(data: data, percent: $0) != nil }
            #expect(allowed == (data == 0 ? [] : data > 212 ? [0] : [0, max(20, 200 / data)]))
        }
        #expect(BlockShape(data: 212, percent: 20)?.count == Parity.longestBlock)
        #expect(BlockShape(data: 1, percent: 200)?.parity == 2)
    }

    /// A packet that fits the layout but not the picture it claims to be
    /// part of. The picture is given up, and the next keyframe shows.
    @Test func givesUpAPictureWithAPacketThatDoesNotFit() throws {
        let changes: [[Int: UInt8]] = [
            [7: 1],                                 // Another time.
            [27: 0x40],                             // Two blocks.
            [28: 0x20, 29: 0x13, 30: 0, 31: 1],     // Four packets of data, not three.
            [28: 0, 29: 0x10],                      // No parity.
            [3: 2, 17: 2],                          // A place that is the next packet's.
            [600: 0],                               // The same packet with something else in it.
        ]
        for change in changes {
            var mac = Mac()
            var stream = PictureStream(codec: .h264)
            let sent = mac.start(), keyframe = mac.start()
            _ = try stream.receive(sent.packets[0])
            // Only the last of them repeats a packet.
            if change.keys.contains(600) { _ = try stream.receive(sent.packets[1]) }
            var wrong = sent.packets[1]
            for (index, value) in change { wrong[index] = value }
            #expect(try VideoPacket(wrong).index == 1 && wrong != sent.packets[1])
            #expect(throws: WireError.malformed) { try stream.receive(wrong) }
            #expect(stream.arriving.isEmpty)
            #expect(try pictures(from: keyframe.packets, &stream) == [keyframe.picture])
        }
    }

    /// Pictures whose packets are each as they should be, but which together
    /// aren't what a Mac sends. Each is refused as its last packet comes.
    @Test func refusesAPictureNoMacSends() throws {
        func refuses(_ note: Comment, bytes count: Int = 3000, without lost: Set<Int> = [],
                     _ changes: SyntheticVideo.Changes) {
            var mac = Mac()
            var stream = PictureStream(codec: .h264)
            let packets = mac.send(count, isKeyframe: true, changes).packets
            #expect(throws: WireError.malformed, note) {
                _ = try pictures(from: packets.enumerated().filter { !lost.contains($0.offset) }.map(\.element), &stream)
            }
            #expect(stream.arriving.isEmpty && stream.needsKeyframe, note)
        }
        for (index, value) in [(0, 0), (0, 2), (1, 1), (2, 1), (3, 0), (3, 3), (4, 0), (5, 4), (5, 5), (6, 1), (7, 1)] {
            refuses("Byte \(index) before the picture is \(value)", .init(header: { $0[index] = UInt8(value) }))
        }
        for last in [7, 8] as [UInt8] {
            // The packet is rebuilt, so its own length doesn't show it.
            refuses("Nothing after its first eight bytes", bytes: 30, without: [0], .init(data: {
                $1[0].replaceSubrange(32..., with: [1, 0, 0, 2, last, 0, 0, 0] + [UInt8](repeating: 0, count: 1096))
            }))
        }
        refuses("It is a keyframe that says it isn't", .init(header: { $0[3] = 1 }))
        refuses("Blocks the wrong way round", bytes: 213 * 1104 - 8, .init(split: [106, 107]))
        refuses("More blocks than it needs", bytes: 10 * 1104 - 8, .init(split: [5, 5]))
        refuses("A block that doesn't follow the one before", bytes: 213 * 1104 - 8, .init(shift: [0, 1]))
        refuses("A block that follows only in its low bits", bytes: 213 * 1104 - 8, .init(shift: [0, 0x10000]))
        refuses("Something after its end, in a packet that was rebuilt", without: [2],
                .init(data: { $1[2][1135] = 1 }))
        refuses("A rebuilt packet that isn't a piece", without: [1], .init(data: { $1[1][25] = 1 }))
        refuses("A rebuilt packet from elsewhere", without: [1], .init(data: { $1[1][17] = 9 }))
        refuses("A rebuilt packet from elsewhere, in its high bits", without: [1], .init(data: { $1[1][19] = 9 }))
    }

    /// All of the data is rebuilt, and isn't where its parity says.
    @Test func refusesParityFromElsewhere() throws {
        var mac = Mac()
        let parity = mac.start(100).packets[1]
        var moved = parity
        moved[3] += 1
        var stream = PictureStream(codec: .h264)
        #expect(throws: WireError.malformed) { try stream.receive(moved) }
        #expect(try stream.receive(parity).count == 1)
    }

    @Test func refusesABlockWithoutParityBesideOneWithIt() throws {
        var mac = Mac()
        let blocks = mac.start(213 * 1104 - 8).blocks
        var bare = blocks[1][0]
        // Its 106 packets of data, its index and its percentage.
        bare.replaceSubrange(28..<32, with: [0, 0, 0x80, 0x1A])
        #expect(try VideoPacket(bare).shape == BlockShape(data: 106, percent: 0))
        var stream = PictureStream(codec: .h264)
        _ = try stream.receive(blocks[0][0])
        #expect(throws: WireError.malformed) { try stream.receive(bare) }
    }

    /// A Mac that begins every block it can, and finishes none, whatever
    /// numbers it gives them.
    @Test(arguments: [1, 2, 3, 0x7FFF_FFFE, 0x7FFF_FFFF, 0x8000_0000, .max] as [UInt32])
    func holdsNoMoreThanThreePictures(_ step: UInt32) throws {
        var mac = Mac()
        var stream = PictureStream(codec: .h264)
        let large = mac.start(4 * 1023 * 1104 - 8)
        #expect(large.blocks.map(\.count) == [1023, 1023, 1023, 1023])
        for turn in 0..<20 as Range<UInt32> {
            for near in 0..<3 as Range<UInt32> {
                let number = turn &* step &+ near
                let packets = large.blocks.map { block in
                    var packet = block[0]
                    packet.replaceSubrange(20..<24, with: withUnsafeBytes(of: number.littleEndian, Array.init))
                    return packet
                }
                #expect(try pictures(from: packets, &stream) == [])
                #expect(stream.arriving.count <= 3)
            }
        }
    }

    /// Damaged packets, in every order, never stop the kit or show a picture
    /// that the Mac didn't send.
    @Test func comesThroughAnythingAMacSends() throws {
        var random = SeededGenerator(7)
        for round in 0..<100 {
            var mac = Mac(codec: round.isMultiple(of: 2) ? .h264 : .hevc)
            var stream = PictureStream(codec: mac.codec)
            let sent = [mac.start()] + (0..<4).map { _ in mac.send(Int.random(in: 20...6000, using: &random)) }
            for packet in sent.flatMap(\.packets).shuffled(using: &random) {
                var packet = packet
                switch Int.random(in: 0..<6, using: &random) {
                // Only the header, which says what to make of the packet.
                case 0: packet[Int.random(in: 0..<32, using: &random)] ^= 1 << UInt8.random(in: 0..<8, using: &random)
                case 1: packet = packet.prefix(Int.random(in: 0...packet.count, using: &random))
                case 2: packet = Data(random.bytes(Int.random(in: 0...1136, using: &random)))
                default: break
                }
                for picture in (try? stream.receive(packet)) ?? [] {
                    #expect(sent.contains { $0.picture.bytes == picture.bytes })
                }
                #expect(stream.arriving.count <= 3)
            }
            // However far a damaged number led it, one from there shows.
            mac.video.number = (stream.newest ?? 0) &+ 1
            let keyframe = mac.start()
            #expect(try pictures(from: keyframe.packets, &stream) == [keyframe.picture])
        }
    }
}
