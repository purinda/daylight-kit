import Foundation
import Testing
@testable import DaylightMedia

/// The system's Opus decoder, given 5 ms packets of made-up tones. Run
/// these on iOS as well as on a Mac: each has a decoder of its own.
@Suite(.timeLimit(.minutes(1))) struct SoundDecoderTests {
    /// Packets that begin after the decoder has settled, and make a whole
    /// number of waves of both tones: 50 ms.
    private static let steady = 10

    private static func decode(_ packets: [Data?], with decoder: SoundDecoder) -> [[Float]] {
        packets.map { packet in
            var samples: [Float] = []
            #expect(decoder.decode(packet) { samples = Array($0) })
            return samples
        }
    }

    private static func expectTones(in samples: [Float], within tolerance: Double = 0.03) {
        let amplitude = SyntheticSound.amplitude
        #expect(abs(SyntheticSound.amount(of: SyntheticSound.left, in: samples, channel: 0) - amplitude) < tolerance)
        #expect(abs(SyntheticSound.amount(of: SyntheticSound.right, in: samples, channel: 1) - amplitude) < tolerance)
        // Neither side has the other's tone.
        #expect(SyntheticSound.amount(of: SyntheticSound.right, in: samples, channel: 0) < tolerance)
        #expect(SyntheticSound.amount(of: SyntheticSound.left, in: samples, channel: 1) < tolerance)
    }

    @Test func decodesEveryPacketToFiveMilliseconds() throws {
        let packets = try #require(SyntheticSound.packets(40))
        let decoded = Self.decode(packets, with: try #require(SoundDecoder()))
        // The first is short, by as much as the encoder looks ahead.
        #expect(decoded[0].count <= 480 && decoded.dropFirst().allSatisfy { $0.count == 480 })
        Self.expectTones(in: Array(decoded[20..<20 + Self.steady].joined()))
        Self.expectTones(in: Array(decoded[30..<30 + Self.steady].joined()))
    }

    /// Half a second from the encoder that a Mac uses, which isn't the
    /// system's.
    private static func packetsFromAMac() throws -> [Data] {
        struct Tone: Decodable { let packets: [String] }
        let url = try #require(Bundle.module.url(forResource: "sound-tone-v1", withExtension: "json",
                                                 subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Tone.self, from: Data(contentsOf: url)).packets.map { packet in
            let digits = Array(packet)
            return try Data(stride(from: 0, to: digits.count, by: 2).map {
                try #require(UInt8(String(digits[$0...$0 + 1]), radix: 16))
            })
        }
    }

    /// The host's own tests hold libopus to the same: over 400 ms, each tone
    /// within 5% of its level, and under 1% of it on the other side.
    @Test func decodesWhatAMacEncodes() throws {
        let packets = try Self.packetsFromAMac()
        #expect(packets.count == 100)
        let decoded = Self.decode(packets, with: try #require(SoundDecoder()))
        #expect(decoded.dropFirst().allSatisfy { $0.count == 480 })
        let samples = decoded[20...].joined()
        for (side, tone, other) in [(0, SyntheticSound.left, SyntheticSound.right),
                                    (1, SyntheticSound.right, SyntheticSound.left)] {
            let level = SyntheticSound.amount(of: tone, in: samples, channel: side) / SyntheticSound.amplitude
            let stray = SyntheticSound.amount(of: other, in: samples, channel: side) / SyntheticSound.amplitude
            #expect(abs(level - 1) < 0.05 && stray < 0.01)
        }
    }

    /// One packet or two in a row are lost, at each place in a block of
    /// four. Neither the gap nor what follows it can be told by its level,
    /// and 60 ms later the sound is as it would have been.
    @Test(arguments: [1, 2]) func fillsInForPacketsLostFromAMac(inARow lost: Int) throws {
        let packets = try Self.packetsFromAMac()
        let gaps = [20, 41, 62, 83].map { $0..<$0 + lost }
        let whole = Self.decode(packets, with: try #require(SoundDecoder()))
        let decoded = Self.decode(packets.enumerated().map { index, packet in
            gaps.contains { $0.contains(index) } ? nil : packet
        }, with: try #require(SoundDecoder()))
        #expect(decoded.dropFirst().allSatisfy { $0.count == 480 })
        #expect(decoded.dropFirst(20).joined().allSatisfy { abs($0) < 0.7 })
        for gap in gaps {
            let filled = decoded[gap].joined()
            let level = (filled.reduce(0) { $0 + Double($1 * $1) } / Double(filled.count)).squareRoot()
            #expect(abs(level / (SyntheticSound.amplitude / 2.0.squareRoot()) - 1) < 0.15)
            for later in gap.upperBound + 12..<gap.upperBound + 14 {
                #expect(zip(decoded[later], whole[later]).allSatisfy { abs($0 - $1) < 0.05 })
            }
        }
    }

    /// A lost packet is filled with sound like that before it, and the sound
    /// after it is as it would have been.
    @Test(arguments: [1, 2, 4]) func fillsInForLostPackets(inARow lost: Int) throws {
        let packets: [Data?] = try #require(SyntheticSound.packets(60))
        let gap = 25..<25 + lost
        let decoder = try #require(SoundDecoder())
        let decoded = Self.decode(packets.enumerated().map { gap.contains($0) ? nil : $1 }, with: decoder)
        #expect(decoded.dropFirst().allSatisfy { $0.count == 480 })

        func level(_ samples: [Float]) -> Double {
            (samples.reduce(0) { $0 + Double($1 * $1) } / Double(samples.count)).squareRoot()
        }
        let before = level(decoded[24])
        for filled in decoded[gap] {
            #expect(level(filled) > before * 0.5 && level(filled) < before * 1.3)
        }
        // No click: nothing is louder than the tones are.
        #expect(decoded[20..<40].joined().allSatisfy { abs($0) < 0.75 })
        Self.expectTones(in: Array(decoded[40..<40 + Self.steady].joined()))
    }

    @Test func goesOnAfterAPacketThatIsNotSound() throws {
        let packets = try #require(SyntheticSound.packets(80))
        let decoder = try #require(SoundDecoder())
        _ = Self.decode(packets[..<20].map { $0 }, with: decoder)
        // Nothing at all, more than Opus allows, and 10 ms of silence.
        for wrong in [Data(), Data(count: SoundDecoder.longestPacket + 1), Data([0xF4, 0xFF, 0xFE])] {
            #expect(!decoder.decode(wrong) { _ in Issue.record("Decoded what isn't sound") })
        }
        // Whatever it makes of these, it must neither crash nor stop, and
        // the tones come back.
        var random = SeededGenerator(4)
        for size in [1, 2, 60, 120, 1275] {
            _ = decoder.decode(Data(random.bytes(size))) { #expect($0.count <= 480) }
        }
        let decoded = Self.decode(packets[20...].map { $0 }, with: decoder)
        Self.expectTones(in: Array(decoded[50..<50 + Self.steady].joined()))
    }

    @Test func beginsAfreshOnceReset() throws {
        let packets = try #require(SyntheticSound.packets(30))
        let decoder = try #require(SoundDecoder())
        let first = Self.decode(packets, with: decoder)
        decoder.reset()
        // The first packet of all is short, and is whole after a reset.
        #expect(Self.decode(packets, with: decoder).dropFirst() == first.dropFirst())
    }
}
