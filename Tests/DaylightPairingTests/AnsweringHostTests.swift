import Foundation
import Network
import Testing
@testable import DaylightPairing

extension AnsweringHost {
    /// A rule that takes any address as given, for tests that follow a
    /// name: on loopback, no name passes ``isLocal``.
    static let anyName: @Sendable (AnsweringHost) -> Bool = { _ in true }
}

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

    @Test func acceptsOnlyAnAddressThatStaysOnThisNetwork() throws {
        func accepts(_ given: String, from address: String) throws -> Bool {
            try #require(AnsweringHost(given: given, remote: reached(address))).isLocal
        }
        // The IPv4 address that answered, as the host writes one.
        #expect(try accepts("192.168.1.20", from: "192.168.1.20"))
        #expect(try accepts("127.0.0.1", from: "127.0.0.1"))
        #expect(try !accepts("192.168.1.21", from: "192.168.1.20"))
        #expect(try !accepts("192.168.001.020", from: "192.168.1.20"))
        // A .local name, in any case and with or without Bonjour's dot, that
        // an address other than loopback answered.
        #expect(try accepts("studio-mac.local", from: "192.168.1.20"))
        #expect(try accepts("Studio-Mac.LOCAL.", from: "10.0.0.7"))
        #expect(try accepts("büro-mac.local", from: "169.254.3.4"))
        for loopback in ["127.0.0.1", "127.200.0.1"] {
            #expect(try !accepts("studio-mac.local", from: loopback), "\(loopback)")
        }
        // Anything else, such as a DNS name or a bare host name.
        for given in ["", ".", "local", ".local", "local.", ".local.", "studio-mac.local..", "studio-mac",
                      "localhost", "studio-mac.example.com", "studio-mac.local.example.com", "studio-mac.locale",
                      "studio-mac.ｌｏｃａｌ", "192.168.1.20."] {
            #expect(try !accepts(given, from: "192.168.1.20"), "\(given)")
        }
    }
}
