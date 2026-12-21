import DaylightIdentity
import Foundation
import Testing
import os
@testable import DaylightPairing

/// Runs `body`, keeping its typed error.
private func outcome<Found>(_ body: () async throws(HostCheckError) -> Found) async -> Result<Found, HostCheckError> {
    do throws(HostCheckError) { return .success(try await body()) } catch { return .failure(error) }
}

/// Another ID, which the host's fixtures do not use.
private let otherID = "13579bdf-0246-4ace-8bdf-0123456789ab"

/// A check with time to spare on a busy machine. No test waits for a
/// request to run out of time. It has the address rule the app gets,
/// unless a test takes another: on loopback no name passes the real rule,
/// so tests that follow a name take any name.
private func checker(_ identity: DeviceIdentity,
                     accepting: (@Sendable (AnsweringHost) -> Bool)? = nil) -> PairedHostCheck {
    guard let accepting else { return PairedHostCheck(identity: identity, requestTimeout: .seconds(10)) }
    return PairedHostCheck(identity: identity, requestTimeout: .seconds(10), accepting: accepting)
}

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
        let check = checker(identity, accepting: AnsweringHost.anyName)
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
        let check = checker(identity, accepting: AnsweringHost.anyName)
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
        let check = checker(identity)
        #expect(try await outcome { () async throws(HostCheckError) in
            try await check.find(among: hosts, host: "127.0.0.1", port: host.httpPort)
        }.get().name == "Old Name")
    }

    @Test(.timeLimit(.minutes(1))) func contactsNothingWithoutPairedMacs() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let check = checker(try DeviceIdentity.generate())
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
        let check = checker(identity)
        #expect(try await outcome { () async throws(HostCheckError) in
            try await check.find(among: [earlier, current], host: "127.0.0.1", port: host.httpPort)
        }.get().certificate == mac.certificate)
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.find(among: [current, earlier], host: "127.0.0.1", port: host.httpPort)
        } == .failure(.notFound))
        // The pin failed before this device presented its certificate.
        #expect(await host.clientCertificates() == [identity.certificate])
    }

    // MARK: Where this device last reached the Mac

    @Test(.timeLimit(.minutes(1))) func findsAPairedMacWhereItLastAnswered() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let identity = try DeviceIdentity.generate()
        // On loopback no name passes the address rule, so this test takes
        // any name.
        let client = PairingClient(identity: identity, approvalWindow: .seconds(30), requestTimeout: .seconds(10),
                                   accepting: AnsweringHost.anyName)
        let pairing = Task { try await client.pair(with: host.hostID, host: "localhost", port: host.httpPort, pin: PairingPIN("1234")!) }
        try await host.wait(for: .held)
        host.decide(pin: "1234")
        let paired = try await pairing.value
        let check = checker(identity, accepting: AnsweringHost.anyName)
        #expect(try await outcome { () async throws(HostCheckError) in try await check.find(paired) }.get() == paired)
        // By name, then over TLS to the address that answered.
        #expect(await host.hostHeaders().suffix(2) == ["localhost:\(host.httpPort)", "127.0.0.1:\(host.httpsPort)"])
    }

    @Test(.timeLimit(.minutes(1))) func followsTheMacsNameAndIPv4Address() async throws {
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let stored = try pairing(with: mac, as: identity, address: HostAddress(host: "localhost", port: host.httpPort))
        let check = checker(identity, accepting: AnsweringHost.anyName)
        let found = try await outcome { () async throws(HostCheckError) in try await check.find(stored) }.get()
        #expect(found.name == "Studio Mac")
        #expect(found.address == HostAddress(host: "localhost", port: host.httpPort, lastIPv4: "127.0.0.1"))
    }

    @Test(.timeLimit(.minutes(1))) func triesTheLastIPv4AddressWhenTheNameDoesNotLeadToTheMac() async throws {
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        // The first host to answer, by name, is another Mac.
        let calls = OSAllocatedUnfairLock(initialState: 0), id = mac.id
        let host = try await SyntheticHost(fault: .rewrite(.serverInfo) { body in
            calls.withLock { $0 += 1; return $0 } == 1 ? body.replacingOccurrences(of: id, with: otherID) : body
        }, mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let address = HostAddress(host: "localhost", port: host.httpPort, lastIPv4: "127.0.0.1")
        let stored = try pairing(with: mac, as: identity, address: address)
        let check = checker(identity, accepting: AnsweringHost.anyName)
        let found = try await outcome { () async throws(HostCheckError) in try await check.find(stored) }.get()
        // It keeps the name as given, to try first again next time.
        #expect(found.address == address)
        #expect(await host.hostHeaders() == ["localhost:\(host.httpPort)", "127.0.0.1:\(host.httpPort)",
                                             "127.0.0.1:\(host.httpsPort)"])
    }

    @Test(.timeLimit(.minutes(1))) func triesTheSameAddressOnce() async throws {
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make(), id = mac.id
        let host = try await SyntheticHost(fault: .rewrite(.serverInfo) { $0.replacingOccurrences(of: id, with: otherID) },
                                           mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let stored = try pairing(with: mac, as: identity,
                                 address: HostAddress(host: "127.0.0.1", port: host.httpPort, lastIPv4: "127.0.0.1"))
        let check = checker(identity)
        #expect(await outcome { () async throws(HostCheckError) in try await check.find(stored) } == .failure(.notFound))
        #expect(await host.requests() == ["/serverinfo"])
    }

    @Test(.timeLimit(.minutes(1))) func neverShowsThisDeviceToAnImpostorAtTheRememberedAddress() async throws {
        // The impostor claims the paired Mac's ID and would trust this
        // device, at both the name and the IPv4 address this device
        // remembers. It records every client certificate that reaches it.
        let mac = try SyntheticHost.Mac.make()
        let impostor = try SyntheticHost.Mac.make(id: mac.id)
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(mac: impostor, trusting: [identity.certificate])
        defer { host.stop() }
        let address = HostAddress(host: "localhost", port: host.httpPort, lastIPv4: "127.0.0.1")
        let check = checker(identity, accepting: AnsweringHost.anyName)
        let stored = try pairing(with: mac, as: identity, address: address)
        #expect(await outcome { () async throws(HostCheckError) in try await check.find(stored) } == .failure(.notFound))
        // At each address the pin failed before this device sent its
        // certificate or a request over TLS.
        #expect(await host.clientCertificates().isEmpty)
        #expect(await host.requests() == ["/serverinfo", "/serverinfo"])
        // Had this device paired with that Mac, its certificate would have
        // arrived.
        let impostorPairing = try pairing(with: impostor, as: identity, address: address)
        _ = try await outcome { () async throws(HostCheckError) in try await check.find(impostorPairing) }.get()
        #expect(await host.clientCertificates() == [identity.certificate])
    }

    @Test(.timeLimit(.minutes(1))) func goesOnAtTheIPv4AddressPastANameOtherThanALocalName() async throws {
        // A remembered name meets the same rule as pairing.
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let address = HostAddress(host: "localhost", port: host.httpPort, lastIPv4: "127.0.0.1")
        let stored = try pairing(with: mac, as: identity, address: address)
        let check = checker(identity)
        let found = try await outcome { () async throws(HostCheckError) in try await check.find(stored) }.get()
        #expect(found.address == address)
        // The name stopped before TLS, so only the IPv4 address saw this
        // device's certificate.
        #expect(await host.hostHeaders() == ["localhost:\(host.httpPort)", "127.0.0.1:\(host.httpPort)",
                                             "127.0.0.1:\(host.httpsPort)"])
        #expect(await host.clientCertificates() == [identity.certificate])
    }

    @Test(.timeLimit(.minutes(1))) func doesNotFindAMacBonjourGaveANameOtherThanALocalName() async throws {
        // A discovered name meets the same rule.
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let hosts = [try pairing(with: mac, as: identity)]
        let discovered = try DiscoveredHost(service: BonjourService(name: "Studio Mac"), host: "localhost",
                                            port: host.httpPort, txt: Data([0]))
        let check = checker(identity)
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.find(among: hosts, at: discovered)
        } == .failure(.notFound))
        #expect(await host.clientCertificates().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingContactsNoHost() async throws {
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let stored = try pairing(with: mac, as: identity,
                                 address: HostAddress(host: "localhost", port: host.httpPort, lastIPv4: "127.0.0.1"))
        let check = checker(identity)
        let finding = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await outcome { () async throws(HostCheckError) in try await check.find(stored) }
        }
        #expect(await finding.value == .failure(.cancelled))
        #expect(await host.requests().isEmpty)
    }

    // MARK: What answers at an address

    @Test(.timeLimit(.minutes(1))) func saysWhatAHostThatIsNotPairedClaims() async throws {
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let claim = HostClaim(id: try #require(UUID(uuidString: mac.id)), name: "Studio Mac")
        let check = checker(identity)
        // With no pairings, and with a pairing with another Mac only.
        let others = [try pairing(with: SyntheticHost.Mac.make(id: otherID), as: identity)]
        for hosts in [[], others] {
            #expect(await outcome { () async throws(HostCheckError) in
                try await check.check(among: hosts, host: "127.0.0.1", port: host.httpPort)
            } == .success(.unpaired(claim)))
        }
        // Each read only the anonymous reply, and nothing saw this device.
        #expect(await host.requests() == ["/serverinfo", "/serverinfo"])
        #expect(await host.clientCertificates().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func saysWhatAHostThatBonjourFoundClaims() async throws {
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac)
        defer { host.stop() }
        let discovered = try DiscoveredHost(service: BonjourService(name: "Studio Mac"), host: "localhost",
                                            port: host.httpPort, txt: Data([0]))
        let claim = HostClaim(id: try #require(UUID(uuidString: mac.id)), name: "Studio Mac")
        let check = checker(try DeviceIdentity.generate(), accepting: AnsweringHost.anyName)
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.check(among: [], at: discovered)
        } == .success(.unpaired(claim)))
        #expect(await host.hostHeaders() == ["localhost:\(host.httpPort)"])
    }

    @Test(.timeLimit(.minutes(1))) func saysWhichPairedMacProvedItAsFindDoes() async throws {
        let identity = try DeviceIdentity.generate()
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let hosts = [try pairing(with: SyntheticHost.Mac.make(id: otherID), as: identity),
                     try pairing(with: mac, as: identity)]
        let check = checker(identity)
        let found = try await outcome { () async throws(HostCheckError) in
            try await check.find(among: hosts, host: "127.0.0.1", port: host.httpPort)
        }.get()
        #expect(found.name == "Studio Mac")
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.check(among: hosts, host: "127.0.0.1", port: host.httpPort)
        } == .success(.paired(found)))
    }

    @Test(.timeLimit(.minutes(1))) func givesAnImpostorsClaimWithoutShowingItThisDevice() async throws {
        // It gives the paired Mac's ID, has another certificate, and would
        // trust this device.
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(mac: SyntheticHost.Mac.make(id: mac.id), trusting: [identity.certificate])
        defer { host.stop() }
        let hosts = [try pairing(with: mac, as: identity)]
        let claim = HostClaim(id: try #require(UUID(uuidString: mac.id)), name: "Studio Mac")
        let check = checker(identity)
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.check(among: hosts, host: "127.0.0.1", port: host.httpPort)
        } == .success(.unpaired(claim)))
        #expect(await host.clientCertificates().isEmpty)
        #expect(await host.requests() == ["/serverinfo"])
    }

    @Test(.timeLimit(.minutes(1))) func givesTheClaimOfAMacThatNoLongerTrustsThisDevice() async throws {
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(mac: mac, trusting: [])
        defer { host.stop() }
        let hosts = [try pairing(with: mac, as: identity)]
        let claim = HostClaim(id: try #require(UUID(uuidString: mac.id)), name: "Studio Mac")
        let check = checker(identity)
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.check(among: hosts, host: "127.0.0.1", port: host.httpPort)
        } == .success(.unpaired(claim)))
        // The Mac saw this device's certificate, as the one it was paired
        // with would.
        #expect(await host.clientCertificates() == [identity.certificate])
    }

    @Test(.timeLimit(.minutes(1))) func namesAClaimForDisplayOrByItsAddress() async throws {
        let mac = try SyntheticHost.Mac.make()
        let id = try #require(UUID(uuidString: mac.id))
        let check = checker(try DeviceIdentity.generate())
        for (name, shown) in [(" Studio \t Mac ", "Studio Mac"), ("  ", "127.0.0.1")] {
            let host = try await SyntheticHost(fault: .rewrite(.serverInfo) {
                $0.replacingOccurrences(of: "Studio Mac", with: name)
            }, mac: mac)
            defer { host.stop() }
            #expect(await outcome { () async throws(HostCheckError) in
                try await check.check(among: [], host: "127.0.0.1", port: host.httpPort)
            } == .success(.unpaired(HostClaim(id: id, name: shown))))
        }
    }

    @Test(.timeLimit(.minutes(1))) func findsNoHostWhereTheAddressDoesNotLeadStraightToIt() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let check = checker(try DeviceIdentity.generate())
        // A name that leads to this device, and a Mac that serves on
        // another address, as behind a router.
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.check(among: [], host: "localhost", port: host.httpPort)
        } == .failure(.notFound))
        let routed = try await SyntheticHost(fault: .rewrite(.serverInfo) {
            $0.replacingOccurrences(of: "<LocalIP>127.0.0.1</LocalIP>", with: "<LocalIP>192.168.1.20</LocalIP>")
        })
        defer { routed.stop() }
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.check(among: [], host: "127.0.0.1", port: routed.httpPort)
        } == .failure(.notFound))
        #expect(await routed.requests() == ["/serverinfo"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["::1", "[::1]", "fd00::20", "fe80::1%en0", "[fe80::1%en0]", "127.0.0.01"])
    func contactsNoHostAtAnAddressNoneCanAnswerAt(_ address: String) async throws {
        // Were the address contacted, the cancelled task would end that
        // first, as `cancellingACheckContactsNoHost` shows.
        let check = checker(try DeviceIdentity.generate())
        let checking = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await outcome { () async throws(HostCheckError) in
                try await check.check(among: [], host: address)
            }
        }
        #expect(await checking.value == .failure(.notFound))
    }

    @Test(.timeLimit(.minutes(1))) func findsNoHostWhereNothingAnswers() async throws {
        let check = checker(try DeviceIdentity.generate())
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.check(among: [], host: "127.0.0.1", port: 1)
        } == .failure(.notFound))
    }

    @Test(.timeLimit(.minutes(1))) func cancellingACheckContactsNoHost() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let check = checker(try DeviceIdentity.generate())
        let checking = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await outcome { () async throws(HostCheckError) in
                try await check.check(among: [], host: "127.0.0.1", port: host.httpPort)
            }
        }
        #expect(await checking.value == .failure(.cancelled))
        #expect(await host.requests().isEmpty)
    }
}
