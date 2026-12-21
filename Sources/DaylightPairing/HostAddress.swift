import Foundation

/// Where this device reaches a paired Mac on the local network.
///
/// A Mac's `.local` name still resolves when its Show on Local Network
/// setting is off, and follows the Mac when its address changes. An IPv4
/// address still works where multicast DNS is blocked, but the network may
/// give it to another device. So a Mac is looked for at ``host`` first, then
/// at ``lastIPv4``, and only a Mac that proves itself is accepted at either.
public struct HostAddress: Sendable, Hashable, Codable {
    /// A host name, such as the Mac's `.local` name, or an IPv4 address: as
    /// given when pairing, or where Bonjour last found the Mac.
    public let host: String
    /// The port the Mac takes pairing requests on.
    public let port: UInt16
    /// The IPv4 address the Mac last answered from, in dotted decimal. Nil
    /// if it is not known.
    public let lastIPv4: String?

    public init(host: String, port: UInt16 = PairingClient.port, lastIPv4: String? = nil) {
        self.host = host
        self.port = port
        self.lastIPv4 = lastIPv4
    }

    /// `bytes`, an IPv4 address in network byte order, in dotted decimal.
    static func dotted(_ bytes: Data) -> String {
        bytes.map(String.init).joined(separator: ".")
    }

    /// The IPv4 address `text` in network byte order, if it is written as
    /// the host writes one: four decimal numbers from 0 to 255 without
    /// leading zeros, separated by dots.
    static func ipv4(_ text: String) -> Data? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var address = Data()
        for part in parts {
            guard part.utf8.allSatisfy({ (0x30...0x39).contains($0) }), part == "0" || part.first != "0",
                  let byte = UInt8(part) else { return nil }
            address.append(byte)
        }
        return address
    }

    /// Whether `text` is written as a host name: up to 253 bytes of labels
    /// separated by dots, each 1 to 63 bytes of letters, digits, hyphens and
    /// underscores with no hyphen at either end. IPv4 addresses are too.
    static func isName(_ text: String) -> Bool {
        text.utf8.count <= 253 && text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }
    }
}
