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

    /// Whether the address as given leads straight to one other machine, as
    /// far as this device can tell: it is the IPv4 address that answered, or
    /// a host name that such a machine's address answered. A name counts as
    /// the address it led to, so it proves what typing that address would,
    /// and no more. An address that is never one other machine's fails, such
    /// as loopback, multicast or broadcast.
    ///
    /// The host must also say that it serves on the address that answered.
    /// That is what rules out a router's forwarded port.
    var isDirect: Bool {
        if let literal = HostAddress.ipv4(given) { return literal == ipv4 }
        guard let network = ipv4.first else { return false }
        return network != 0 && network != 127 && network < 224
    }

    /// Whether a host can answer at `given`: an IPv4 address as the host
    /// writes one, or a host name, with or without the dot that ends a full
    /// one. Nothing is sent to any other address. A host listens on IPv4
    /// only, so none answers at an IPv6 address. A name that ends in a
    /// number is an IPv4 address written another way, and may lead
    /// elsewhere than it reads: the system takes 192.168.276 for
    /// 192.168.1.20.
    static func canAnswer(at given: String) -> Bool {
        if HostAddress.ipv4(given) != nil { return true }
        let name = given.hasSuffix(".") ? String(given.dropLast()) : given
        guard HostAddress.isName(name), let last = name.split(separator: ".").last?.lowercased() else { return false }
        let isNumber = last.allSatisfy(\.isNumber) || last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit)
        return !isNumber
    }
}
