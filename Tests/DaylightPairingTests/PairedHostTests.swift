import Foundation
import Testing
import DaylightPairing

/// A pairing as an app stores it.
struct PairedHostTests {
    private static let stored = PairedHost(
        certificate: Data([0x30, 0x82]), pairID: Data([0x01, 0x02, 0x03]),
        hostID: UUID(uuidString: "02468ace-1357-4bdf-bdef-0123456789ab")!, name: "Studio Mac",
        address: HostAddress(host: "studio-mac.local", port: 47989, lastIPv4: "192.168.1.20"))

    @Test func readsAPairingAsAnAppStoredIt() throws {
        // Renaming a property must not lose the pairings apps have stored.
        let json = #"""
            {"certificate":"MII=","pairID":"AQID","hostID":"02468ACE-1357-4BDF-BDEF-0123456789AB",
             "name":"Studio Mac","address":{"host":"studio-mac.local","port":47989,"lastIPv4":"192.168.1.20"}}
            """#
        #expect(try JSONDecoder().decode(PairedHost.self, from: Data(json.utf8)) == Self.stored)
    }

    @Test func readsAnAddressWithNoIPv4Address() throws {
        let json = #"{"host":"studio-mac.local","port":47989}"#
        #expect(try JSONDecoder().decode(HostAddress.self, from: Data(json.utf8))
                == HostAddress(host: "studio-mac.local"))
    }

    @Test func keepsAPairingThroughStorage() throws {
        let data = try JSONEncoder().encode(Self.stored)
        #expect(try JSONDecoder().decode(PairedHost.self, from: data) == Self.stored)
    }
}
