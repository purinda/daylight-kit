import Foundation
import Network

/// Where a host answered: the address a first request went to, as given,
/// and the IPv4 address that answered it. Every later request goes to that
/// IPv4 address, so a name that leads to several machines cannot switch
/// hosts in the middle of an exchange.
struct AnsweringHost: Equatable, Sendable {
    /// The address as given: a host name or an IPv4 address.
    let given: String
    private let address: IPv4Address

    /// The host that answered a request to `given` from `remote`, the
    /// endpoint the request's connection reached, or nil if that was not an
    /// IPv4 address.
    init?(given: String, remote: NWEndpoint?) {
        guard case .hostPort(.ipv4(let address), _)? = remote else { return nil }
        self.given = given
        self.address = address
    }

    /// The IPv4 address that answered, in network byte order.
    var ipv4: Data { address.rawValue }

    /// The IPv4 address that answered, in dotted decimal, as later
    /// requests' Host header gives it.
    var dotted: String { HostAddress.dotted(ipv4) }

    /// Port `port` at the IPv4 address that answered.
    func endpoint(_ port: UInt16) -> NWEndpoint {
        .hostPort(host: .ipv4(address), port: NWEndpoint.Port(rawValue: port) ?? .any)
    }

    /// Whether the address as given can lead only to a host on this
    /// network, as the Mac app requires: it is the IPv4 address that
    /// answered, or a `.local` name, with or without the dot Bonjour ends
    /// one with, that an address other than loopback answered. A DNS name
    /// fails, even one that leads to a Mac on this network.
    var isLocal: Bool {
        if let literal = HostAddress.ipv4(given) { return literal == ipv4 }
        let name = given.hasSuffix(".") ? given.dropLast() : Substring(given)
        return name.count > ".local".count && name.lowercased().hasSuffix(".local") && ipv4.first != 127
    }
}
