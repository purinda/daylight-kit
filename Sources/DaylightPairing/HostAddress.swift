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
}
