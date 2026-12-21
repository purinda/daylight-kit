import Foundation
import Network
import Testing
@testable import DaylightPairing

/// Where a host answered, and where later requests go.
struct AnsweringHostTests {
    /// The endpoint a connection to `port` at `address` reached.
    private func reached(_ address: String, _ port: UInt16 = 47989) -> NWEndpoint {
        .hostPort(host: .ipv4(IPv4Address(address)!), port: NWEndpoint.Port(rawValue: port)!)
    }

    @Test func sendsLaterRequestsToTheIPv4AddressThatAnswered() throws {
        let answering = try #require(AnsweringHost(given: "studio-mac.local", remote: reached("192.168.1.20")))
        #expect(answering.given == "studio-mac.local")
        #expect(answering.ipv4 == Data([192, 168, 1, 20]))
        #expect(answering.dotted == "192.168.1.20")
        #expect(answering.endpoint(47984) == reached("192.168.1.20", 47984))
    }

    @Test func needsAnAnswerFromAnIPv4Address() {
        let others: [NWEndpoint?] = [
            nil,
            .hostPort(host: .ipv6(IPv6Address("fe80::1")!), port: 47989),
            .hostPort(host: .name("studio-mac.local", nil), port: 47989),
            .service(name: "Studio Mac", type: "_nvstream._tcp", domain: "local.", interface: nil),
        ]
        for remote in others { #expect(AnsweringHost(given: "studio-mac.local", remote: remote) == nil, "\(remote)") }
    }
}
