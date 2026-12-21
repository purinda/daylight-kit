import DaylightIdentity
import Foundation
import Testing
@testable import DaylightPairing

/// Runs `body`, keeping its typed error.
private func outcome(_ body: () async throws(HostCheckError) -> PairedHost) async -> Result<PairedHost, HostCheckError> {
    do throws(HostCheckError) { return .success(try await body()) } catch { return .failure(error) }
}

/// Another ID, which the host's fixtures do not use.
private let otherID = "13579bdf-0246-4ace-8bdf-0123456789ab"

/// A pairing with `mac` as `identity` stored it: by default under an old
/// name, at a stale address where nothing listens.
private func pairing(with mac: SyntheticHost.Mac, as identity: DeviceIdentity, name: String = "Old Name",
                     address: HostAddress = HostAddress(host: "127.0.0.1", port: 1)) throws -> PairedHost {
    PairedHost(certificate: mac.certificate,
               pairID: PairID.derive(hostCertificate: mac.certificate, clientCertificate: identity.certificate),
               hostID: try #require(UUID(uuidString: mac.id)), name: name, address: address)
}

/// Finding paired Macs through the public calls, against synthetic hosts on
/// loopback.
struct PairedHostFindTests {
    @Test(.timeLimit(.minutes(1))) func findsWhichPairedMacAnswersAtAnAddressAndFollowsIt() async throws {
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let stored = try pairing(with: mac, as: identity)
        let hosts = [try pairing(with: SyntheticHost.Mac.make(id: otherID), as: identity), stored]
        let check = PairedHostCheck(identity: identity)
        let found = try await outcome { () async throws(HostCheckError) in
            try await check.find(among: hosts, host: "localhost", port: host.httpPort)
        }.get()
        // The pairing follows the Mac to where it answered, with the name
        // it now gives.
        #expect(found == PairedHost(certificate: stored.certificate, pairID: stored.pairID, hostID: stored.hostID,
                                    name: "Studio Mac",
                                    address: HostAddress(host: "localhost", port: host.httpPort, lastIPv4: "127.0.0.1")))
    }

    @Test(.timeLimit(.minutes(1))) func findsAPairedMacWhereBonjourFoundIt() async throws {
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let hosts = [try pairing(with: mac, as: identity)]
        let discovered = try DiscoveredHost(service: BonjourService(name: "Studio Mac"), host: "localhost",
                                            port: host.httpPort, txt: Data([0]))
        let check = PairedHostCheck(identity: identity)
        let found = try await outcome { () async throws(HostCheckError) in
            try await check.find(among: hosts, at: discovered)
        }.get()
        #expect(found.address == HostAddress(host: "localhost", port: host.httpPort, lastIPv4: "127.0.0.1"))
    }

    @Test(.timeLimit(.minutes(1))) func keepsTheNameWhenTheMacGivesNone() async throws {
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(fault: .rewrite(.pairedServerInfo) {
            $0.replacingOccurrences(of: "Studio Mac", with: "   ")
        }, mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let hosts = [try pairing(with: mac, as: identity)]
        let check = PairedHostCheck(identity: identity)
        #expect(try await outcome { () async throws(HostCheckError) in
            try await check.find(among: hosts, host: "127.0.0.1", port: host.httpPort)
        }.get().name == "Old Name")
    }

    @Test(.timeLimit(.minutes(1))) func contactsNothingWithoutPairedMacs() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let check = PairedHostCheck(identity: try DeviceIdentity.generate())
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.find(among: [], host: "127.0.0.1", port: host.httpPort)
        } == .failure(.notFound))
        #expect(await host.requests().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func usesTheLastPairingWithTheSameMac() async throws {
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let current = try pairing(with: mac, as: identity)
        // An earlier pairing with the same Mac, before it had this certificate.
        let earlier = try pairing(with: SyntheticHost.Mac.make(id: mac.id), as: identity)
        let check = PairedHostCheck(identity: identity)
        #expect(try await outcome { () async throws(HostCheckError) in
            try await check.find(among: [earlier, current], host: "127.0.0.1", port: host.httpPort)
        }.get().certificate == mac.certificate)
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.find(among: [current, earlier], host: "127.0.0.1", port: host.httpPort)
        } == .failure(.notFound))
        // The pin failed before this device presented its certificate.
        #expect(await host.clientCertificates() == [identity.certificate])
    }
}
