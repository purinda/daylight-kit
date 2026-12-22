import DaylightWire
import Foundation
import Testing
@testable import DaylightMedia

@Suite struct MediaDatagramTests {
    private static let bytes: [UInt8] = [1, 1, 0x01, 0x02, 0x03, 0x04, 0xF1, 0xF2, 0xF3, 0xF4, 7, 8, 9]

    @Test func readsADatagram() throws {
        // A slice too, which is read from its own start.
        for bytes in [Data(Self.bytes), (Data([5, 5]) + Self.bytes).dropFirst(2)] {
            let datagram = try MediaDatagram(bytes)
            #expect(datagram.channel == .video)
            #expect(datagram.sequence == 0x0102_0304)
            #expect(datagram.sent == 0xF1F2_F3F4)
            #expect(datagram.packet == Data([7, 8, 9]))
            #expect(datagram.packet.startIndex == 0)
        }
        #expect(try MediaDatagram(Data([1, 2] + Self.bytes.dropFirst(2))).channel == .audio)
        #expect(try MediaDatagram(Data(Self.bytes + [UInt8](repeating: 0, count: 1139))).packet.count == 1142)
    }

    @Test func refusesWhatItDoesNotKnow() {
        for length in 0...10 {
            #expect(throws: WireError.truncated) { try MediaDatagram(Data(Self.bytes.prefix(length))) }
        }
        #expect(throws: WireError.malformed) { try MediaDatagram(Data(Self.bytes + [UInt8](repeating: 0, count: 1140))) }
        for (index, value) in [(0, 0), (0, 2), (1, 0), (1, 3)] as [(Int, UInt8)] {
            var bytes = Self.bytes
            bytes[index] = value
            #expect(throws: WireError.malformed) { try MediaDatagram(Data(bytes)) }
        }
    }
}
