@testable import DaylightIdentity
import Foundation
import Testing

struct DERTests {
    @Test func encodesShortAndLongLengths() {
        #expect(DER.length(0) == Data([0x00]))
        #expect(DER.length(127) == Data([0x7F]))
        #expect(DER.length(128) == Data([0x81, 0x80]))
        #expect(DER.length(256) == Data([0x82, 0x01, 0x00]))
        #expect(DER.length(70_000) == Data([0x83, 0x01, 0x11, 0x70]))
    }

    @Test func encodesNonNegativeIntegersMinimally() {
        #expect(DER.integer(0) == Data([0x02, 0x01, 0x00]))
        #expect(DER.integer(2) == Data([0x02, 0x01, 0x02]))
        #expect(DER.integer(0x80) == Data([0x02, 0x02, 0x00, 0x80]))
        #expect(DER.unsignedInteger(Data([0x00, 0x00, 0x7F])) == Data([0x02, 0x01, 0x7F]))
        #expect(DER.unsignedInteger(Data([0xFF])) == Data([0x02, 0x02, 0x00, 0xFF]))
    }

    @Test func encodesObjectIdentifiers() {
        // sha256WithRSAEncryption and commonName, from RFC 4055 and X.520.
        #expect(DER.objectIdentifier([1, 2, 840, 113_549, 1, 1, 11])
                == Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]))
        #expect(DER.objectIdentifier([2, 5, 4, 3]) == Data([0x06, 0x03, 0x55, 0x04, 0x03]))
    }

    @Test func usesUTCTimeUntil2049AndGeneralizedTimeAfter() {
        let utc = Date(timeIntervalSince1970: 1_798_000_000) // 2026-12-23 04:26:40 UTC
        #expect(DER.time(utc) == Data([0x17, 0x0D]) + Data("261223042640Z".utf8))
        let generalized = Date(timeIntervalSince1970: 2_556_143_999 + 1) // 2051-01-01 00:00:00 UTC
        #expect(DER.time(generalized) == Data([0x18, 0x0F]) + Data("20510101000000Z".utf8))
    }

    @Test func wrapsContent() {
        #expect(DER.sequence([DER.null, DER.null]) == Data([0x30, 0x04, 0x05, 0x00, 0x05, 0x00]))
        #expect(DER.explicit(0, DER.integer(2)) == Data([0xA0, 0x03, 0x02, 0x01, 0x02]))
        #expect(DER.bitString(Data([0xAB])) == Data([0x03, 0x02, 0x00, 0xAB]))
        #expect(DER.utf8String("é") == Data([0x0C, 0x02, 0xC3, 0xA9]))
    }
}
