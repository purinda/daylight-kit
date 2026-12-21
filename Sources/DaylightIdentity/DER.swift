import Foundation

/// The few ASN.1 DER encodings a self-signed X.509 certificate needs.
/// Encoding only: certificates from other devices are parsed by the system.
enum DER {
    static func sequence(_ elements: [Data]) -> Data { tagged(0x30, elements.reduce(Data(), +)) }

    static func set(_ elements: [Data]) -> Data { tagged(0x31, elements.reduce(Data(), +)) }

    /// A context-specific, constructed wrapper such as a certificate's version.
    static func explicit(_ number: UInt8, _ content: Data) -> Data { tagged(0xA0 | number, content) }

    static let null = Data([0x05, 0x00])

    /// A non-negative integer from its big-endian magnitude.
    static func unsignedInteger(_ magnitude: Data) -> Data {
        var bytes = Data(magnitude.drop { $0 == 0 })
        if bytes.isEmpty || bytes[bytes.startIndex] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tagged(0x02, bytes)
    }

    static func integer(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.bigEndian) { unsignedInteger(Data($0)) }
    }

    static func objectIdentifier(_ arcs: [UInt64]) -> Data {
        precondition(arcs.count >= 2 && arcs[0] <= 2 && arcs[1] < 40, "invalid object identifier")
        var body = base128(arcs[0] * 40 + arcs[1])
        for arc in arcs.dropFirst(2) { body += base128(arc) }
        return tagged(0x06, body)
    }

    static func bitString(_ bytes: Data) -> Data { tagged(0x03, Data([0]) + bytes) }

    static func utf8String(_ text: String) -> Data { tagged(0x0C, Data(text.utf8)) }

    /// UTCTime until 2049, GeneralizedTime after, as RFC 5280 requires.
    static func time(_ date: Date) -> Data {
        let calendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(identifier: "UTC")!
        let year = calendar.dateComponents(in: utc, from: date).year!
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = utc
        formatter.dateFormat = year < 2050 ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
        return tagged(year < 2050 ? 0x17 : 0x18, Data(formatter.string(from: date).utf8))
    }

    static func tagged(_ tag: UInt8, _ content: Data) -> Data {
        Data([tag]) + length(content.count) + content
    }

    static func length(_ count: Int) -> Data {
        guard count >= 0x80 else { return Data([UInt8(count)]) }
        let bytes = withUnsafeBytes(of: UInt64(count).bigEndian) { Data($0).drop { $0 == 0 } }
        return Data([0x80 | UInt8(bytes.count)]) + bytes
    }

    private static func base128(_ value: UInt64) -> Data {
        var groups = [UInt8(value & 0x7F)]
        var rest = value >> 7
        while rest > 0 {
            groups.append(UInt8(rest & 0x7F) | 0x80)
            rest >>= 7
        }
        return Data(groups.reversed())
    }
}
