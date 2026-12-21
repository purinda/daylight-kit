import Foundation

/// The key-value pairs of a DNS-SD TXT record, as RFC 6763 section 6
/// defines them. A Daylight host publishes an empty record today. The
/// fields are kept so that a later host version can add some.
public struct TXTRecord: Sendable, Hashable {
    /// The largest record accepted, in bytes. Multicast DNS carries at most
    /// 8900 bytes in one message, and DNS-SD recommends far smaller records.
    public static let maximumSize = 8900

    /// The fields by key, in lower case. An attribute given without `=`
    /// has an empty value.
    public let fields: [String: String]

    /// A record with no fields.
    public init() {
        fields = [:]
    }

    /// Parses a record's wire form: a sequence of strings, each one length
    /// byte followed by that many bytes. Fails if a length runs past the
    /// end or the record is larger than ``maximumSize``.
    ///
    /// Entries that RFC 6763 says to ignore are skipped, as are entries
    /// this type cannot represent: an empty string, a missing or
    /// non-printable key, a key that repeats an earlier one in any case,
    /// and a value that is not UTF-8.
    public init(_ data: Data) throws(DiscoveryError) {
        guard data.count <= Self.maximumSize else { throw .txt }
        let bytes = [UInt8](data)
        var fields: [String: String] = [:]
        var index = 0
        while index < bytes.count {
            let length = Int(bytes[index])
            index += 1
            guard length <= bytes.count - index else { throw .txt }
            let entry = bytes[index..<index + length]
            index += length
            let separator = entry.firstIndex(of: UInt8(ascii: "="))
            let key = entry[..<(separator ?? entry.endIndex)]
            guard !key.isEmpty, key.allSatisfy({ (0x20...0x7E).contains($0) }) else { continue }
            let name = String(decoding: key, as: UTF8.self).lowercased()
            guard fields[name] == nil else { continue }
            let value = separator.map { entry[entry.index(after: $0)...] } ?? []
            guard let text = String(data: Data(value), encoding: .utf8) else { continue }
            fields[name] = text
        }
        self.fields = fields
    }
}
