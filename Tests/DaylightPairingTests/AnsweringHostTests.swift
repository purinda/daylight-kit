import Foundation
import Network
import Testing
@testable import DaylightPairing

extension AnsweringHost {
    /// A rule that takes any address as given, for tests that follow a
    /// name: on loopback, no name passes ``isDirect``.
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

    @Test func acceptsOnlyAnAddressThatLeadsToOneOtherMachine() throws {
        func accepts(_ given: String, from address: String) throws -> Bool {
            try #require(AnsweringHost(given: given, remote: reached(address))).isDirect
        }
        // The IPv4 address that answered, as the host writes one.
        #expect(try accepts("192.168.1.20", from: "192.168.1.20"))
        #expect(try accepts("127.0.0.1", from: "127.0.0.1"))
        #expect(try !accepts("192.168.1.21", from: "192.168.1.20"))
        // A name counts as the address it led to, whatever kind of name.
        for given in ["studio-mac.local", "Studio-Mac.LOCAL.", "büro-mac.local", "studio-mac",
                      "studio-mac.home.arpa", "studio-mac.example.com."] {
            for address in ["192.168.1.20", "10.0.0.7", "172.16.0.9", "169.254.3.4", "100.64.0.5", "1.0.0.1",
                            "126.255.255.254", "128.0.0.1", "223.255.255.254"] {
                #expect(try accepts(given, from: address), "\(given) from \(address)")
            }
            // This device, no machine, many machines, and addresses that
            // are never one machine's.
            for address in ["127.0.0.1", "127.200.0.1", "0.0.0.0", "0.1.2.3", "224.0.0.1", "239.255.255.250",
                            "240.0.0.1", "255.255.255.255"] {
                #expect(try !accepts(given, from: address), "\(given) from \(address)")
            }
        }
        #expect(try !accepts("localhost", from: "127.0.0.1"))
    }

    @Test func knowsWhereNoHostCanAnswer() {
        for given in ["192.168.1.20", "studio-mac.local", "Studio-Mac.LOCAL.", "büro-mac.local", "studio-mac",
                      "studio_mac.home.arpa", "studio-mac.example.com.", "localhost", "mac2024", "10.example.com",
                      "0xstudio", "face"] {
            #expect(AnsweringHost.canAnswer(at: given), "\(given)")
        }
        // Not a name or an IPv4 address.
        for given in ["", ".", "..", ".local", "studio-mac..local", "studio-mac.local..", "studio mac.local",
                      "-studio.local", "studio.local/", "http://studio.local", "studio.local:47989", "stu\0dio",
                      String(repeating: "a", count: 64), String(repeating: "a.", count: 127) + "a"] {
            #expect(!AnsweringHost.canAnswer(at: given), "\(given)")
        }
        // IPv6 addresses, with and without brackets and a zone.
        for given in ["::1", "[::1]", "fd00::20", "[FD00::20]", "fe80::1%en0", "[fe80::1%en0]", "::ffff:192.168.1.20"] {
            #expect(!AnsweringHost.canAnswer(at: given), "\(given)")
        }
        // Other ways the system reads an IPv4 address.
        for given in ["192.168.001.020", "192.168.1.20.", "192.168.276", "192.168.1.300", "3232235796", "0xC0A80114",
                      "0x", "0300.0250.1.0x14", "192.168.1.２０"] {
            #expect(!AnsweringHost.canAnswer(at: given), "\(given)")
        }
    }
}
