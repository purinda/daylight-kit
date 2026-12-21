import DaylightWire
import Foundation
import Testing

struct BytesTests {
    @Test func writesIntegersBigEndian() {
        var writer = ByteWriter()
        writer.append(0x01)
        writer.appendBigEndian(UInt16(0x0203))
        writer.appendBigEndian(UInt32(0x0405_0607))
        writer.appendBigEndian(UInt64(0x0809_0A0B_0C0D_0E0F))
        writer.appendZeros(2)
        writer.append([0xAA, 0xBB])
        #expect(writer.data == Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 0, 0, 0xAA, 0xBB]))
    }

    @Test func writesIntegersLittleEndianWhereAFieldSaysSo() {
        var writer = ByteWriter()
        writer.appendBigEndian(UInt32(0x0102_0304))
        writer.appendLittleEndian(UInt32(0x0102_0304))
        writer.appendLittleEndian(UInt16(0x0506))
        writer.appendLittleEndian(Int16(-2))
        #expect(writer.data == Data([1, 2, 3, 4, 4, 3, 2, 1, 6, 5, 0xFE, 0xFF]))
    }

    @Test func readsWhatWasWritten() throws {
        var writer = ByteWriter()
        writer.appendBigEndian(UInt16.max)
        writer.appendBigEndian(UInt64(42))
        writer.appendZeros(3)
        writer.append(7)
        var reader = ByteReader(writer.data)
        #expect(try reader.readBigEndian(UInt16.self) == .max)
        #expect(try reader.readBigEndian(UInt64.self) == 42)
        try reader.skipZeros(3)
        #expect(try reader.readByte() == 7)
        try reader.finish()
    }

    @Test func refusesToReadPastTheEnd() throws {
        var reader = ByteReader(Data([1, 2, 3]))
        #expect(throws: WireError.truncated) { try reader.readBigEndian(UInt32.self) }
        // A failed read consumes nothing.
        #expect(reader.remaining == 3)
        #expect(throws: WireError.truncated) { try reader.read(-1) }
    }

    @Test func requiresReservedBytesToBeZero() {
        var reader = ByteReader(Data([0, 1]))
        #expect(throws: WireError.malformed) { try reader.skipZeros(2) }
    }

    @Test func requiresTheWholeMessageToBeRead() throws {
        var reader = ByteReader(Data([1, 2]))
        _ = try reader.readByte()
        #expect(throws: WireError.malformed) { try reader.finish() }
    }

    @Test func readsASliceFromItsOwnStart() throws {
        let message = Data([9, 9, 0x12, 0x34])
        var reader = ByteReader(message.dropFirst(2))
        #expect(try reader.readBigEndian(UInt16.self) == 0x1234)
    }
}
