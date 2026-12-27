import DaylightWire
import Foundation
import Testing
@testable import DaylightMedia

/// The packets that a Mac's sound comes in, and what makes up for lost ones.
/// The block they are tried on was worked out apart from the Mac's code, and
/// the Mac's own tests read the same file.
@Suite struct SoundPacketTests {
    private struct Vectors: Decodable {
        let opusLengths: [Int]
        let data, repair: [String]
    }

    private let lengths: [Int]
    private let sound: [Data]
    private let repair: [Data]

    init() throws {
        let url = try #require(Bundle.module.url(forResource: "sound-repair-v1", withExtension: "json",
                                                 subdirectory: "Fixtures"))
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
        func bytes(_ hexadecimal: String) throws -> Data {
            let digits = Array(hexadecimal)
            return try Data(stride(from: 0, to: digits.count, by: 2).map {
                try #require(UInt8(String(digits[$0...$0 + 1]), radix: 16))
            })
        }
        lengths = vectors.opusLengths
        sound = try vectors.data.map(bytes)
        repair = try vectors.repair.map(bytes)
    }

    @Test func readsABlockWhoseRepairWrapsTheSequence() throws {
        for (index, packet) in sound.enumerated() {
            #expect(try SoundPacket(packet) == .sound(sequence: 0xFFFC + UInt16(index), payload: packet.dropFirst(12)))
            #expect(SoundPacket.opus(in: Data(packet.dropFirst(12))) == packet[12..<12 + lengths[index]])
        }
        for (index, packet) in repair.enumerated() {
            #expect(try SoundPacket(packet) == .repair(index: index, block: 0xFFFC, bytes: packet.dropFirst(24)))
        }
        // Wherever in its datagram a packet begins.
        #expect(try SoundPacket((Data([9, 9]) + sound[0]).dropFirst(2)) == SoundPacket(sound[0]))
    }

    /// Any two of the six can be lost, in whatever order the rest come, and
    /// no more than two.
    @Test func rebuildsWhateverTwoAreLost() {
        let payloads = sound.map { Data($0.dropFirst(12)) }
        for pattern in 0..<64 {
            let there = (0..<6).filter { pattern >> $0 & 1 == 0 }
            for order in [there, there.reversed()] {
                var block = SoundBlock()
                var known: [Int: Data] = [:]
                for index in order {
                    let rebuilt = index < 4 ? block.insert(payloads[index], at: index)
                        : block.insertRepair(Data(repair[index - 4].dropFirst(24)), at: index - 4)
                    if index < 4 { known[index] = payloads[index] }
                    for (index, payload) in rebuilt {
                        // Nothing that was there is given back again.
                        #expect(known.updateValue(payload, forKey: index) == nil)
                        #expect(payload == payloads[index])
                    }
                }
                #expect(known.count == (there.count >= 4 ? 4 : there.filter { $0 < 4 }.count))
            }
        }
    }

    @Test func givesBackNothingTwice() {
        let payloads = sound.map { Data($0.dropFirst(12)) }
        var block = SoundBlock()
        for index in [0, 1, 3] { #expect(block.insert(payloads[index], at: index).isEmpty) }
        let rebuilt = block.insertRepair(Data(repair[1].dropFirst(24)), at: 1)
        #expect(rebuilt.map(\.index) == [2] && rebuilt.map(\.payload) == [payloads[2]])
        // The one that was lost comes after all, and so does the rest.
        #expect(block.insert(payloads[2], at: 2).isEmpty)
        #expect(block.insertRepair(Data(repair[0].dropFirst(24)), at: 0).isEmpty)
        #expect(block.insert(payloads[0], at: 0).isEmpty)
    }

    private var expectsCompact: Bool {
        #if DAYLIGHT_SESSION_DIAGNOSTICS && DAYLIGHT_REFERENCE_STREAM
        true
        #elseif DAYLIGHT_SESSION_DIAGNOSTICS
        ProcessInfo.processInfo.environment["DAYLIGHT_BENCHMARK"] == "1"
        #else
        false
        #endif
    }

    @Test func compactAudioRequiresAnExplicitDiagnosticBenchmark() throws {
        let header = Data([0x80, 0x62, 0xFF, 0xFE, 0, 0, 0, 5, 0, 0, 0, 0])
        for length in [0, 41, 128] {
            let packet = header + Data(repeating: 1, count: length)
            #expect(throws: WireError.self) { try SoundPacket(packet) }
        }
        for length in [1, 3, 40] {
            let opus = Data(repeating: 8, count: length)
            let packet = header + opus
            if expectsCompact {
                guard case let .sound(sequence, payload) = try SoundPacket(packet) else {
                    Issue.record("Compact packet was treated as repair")
                    return
                }
                #expect(sequence == 0xFFFE)
                #expect(SoundPacket.opus(in: payload) == opus)
            } else {
                #expect(throws: WireError.self) { try SoundPacket(packet) }
            }
        }
    }

    #if DAYLIGHT_REFERENCE_STREAM && DAYLIGHT_SESSION_DIAGNOSTICS
    @Test func referenceStreamDecodesCompactAudioWithoutSimulatorSettings() throws {
        let decoder = try #require(SoundDecoder())
        // A block of unpadded, 5 ms wideband stereo Opus silence.
        for n in 0..<4 {
            let packet = Data([0x80, 0x62, 0, UInt8(n), 0, 0, 0, UInt8(5 * n), 0, 0, 0, 0, 0xAC, 0xFF, 0xFE])
            guard case let .sound(_, payload) = try SoundPacket(packet) else {
                Issue.record("Unexpected repair packet")
                return
            }
            let opus = try #require(SoundPacket.opus(in: payload))
            var count = 0
            #expect(decoder.decode(opus) { count = $0.count })
            if n > 0 { #expect(count == SoundFormat.packetFrames * SoundFormat.channels) }
        }
    }
    #endif

    @Test func refusesWhatNoMacSends() {
        func changed(_ packet: Data, _ index: Int, _ byte: UInt8) -> Data {
            var packet = packet
            packet[index] = byte
            return packet
        }
        let wrong: [Data] = [
            Data(), Data(sound[0].prefix(12)), sound[0].dropLast(), sound[0] + [0], repair[0].dropLast(), repair[0] + [0],
            changed(sound[0], 0, 0x90), changed(sound[0], 1, 0x60),
            // Padding of nothing, of everything, and that isn't all alike.
            changed(sound[0], 139, 0), changed(sound[0], 139, 128), changed(sound[0], 138, 7),
            // A third packet of repair, repair for something else, a block
            // that begins in the middle, and a sequence it can't have.
            changed(repair[0], 12, 2), changed(repair[0], 13, 0x60), changed(repair[0], 15, 0xFD), changed(repair[0], 3, 1),
        ]
        for packet in wrong { #expect(throws: WireError.self) { try SoundPacket(packet) } }
    }
}
