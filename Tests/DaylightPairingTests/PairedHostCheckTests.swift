import DaylightIdentity
import Foundation
import Testing
@testable import DaylightPairing

/// Runs `body`, keeping its typed error.
private func outcome(_ body: () async throws(HostCheckError) -> PairedServerInfo) async
    -> Result<PairedServerInfo, HostCheckError> {
    do throws(HostCheckError) { return .success(try await body()) } catch { return .failure(error) }
}

/// Another ID, which the host's fixtures do not use.
private let otherID = "13579bdf-0246-4ace-8bdf-0123456789ab"

/// A check with time to spare on a busy machine. No test waits for a
/// request to run out of time. It has the address rule the app gets,
/// unless a test takes another.
private func checker(_ identity: DeviceIdentity,
                     accepting: (@Sendable (AnsweringHost) -> Bool)? = nil) -> PairedHostCheck {
    guard let accepting else { return PairedHostCheck(identity: identity, requestTimeout: .seconds(10)) }
    return PairedHostCheck(identity: identity, requestTimeout: .seconds(10), accepting: accepting)
}

/// Looking for a paired Mac at an address, against synthetic hosts on
/// loopback.
struct PairedHostCheckTests {
    /// Looks for any of `macs`, as paired Macs, at `address` and the
    /// pairing port of `host`, as `identity`.
    private func find(_ macs: [SyntheticHost.Mac], at host: SyntheticHost, as identity: DeviceIdentity,
                      address: String = "127.0.0.1", accepting: (@Sendable (AnsweringHost) -> Bool)? = nil)
        async throws -> Result<PairedServerInfo, HostCheckError> {
        var certificates: [UUID: Data] = [:]
        for mac in macs { certificates[try #require(UUID(uuidString: mac.id))] = mac.certificate }
        let check = checker(identity, accepting: accepting)
        return await outcome { [certificates] () async throws(HostCheckError) in
            try await check.confirm(among: certificates, host: address, port: host.httpPort)
        }
    }

    private func find(_ mac: SyntheticHost.Mac, at host: SyntheticHost, as identity: DeviceIdentity,
                      address: String = "127.0.0.1", accepting: (@Sendable (AnsweringHost) -> Bool)? = nil)
        async throws -> Result<PairedServerInfo, HostCheckError> {
        try await find([mac], at: host, as: identity, address: address, accepting: accepting)
    }

    @Test(.timeLimit(.minutes(1))) func findsTheMacItPairedWith() async throws {
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac)
        defer { host.stop() }
        let identity = try DeviceIdentity.generate()
        let client = PairingClient(identity: identity, approvalWindow: .seconds(30), requestTimeout: .seconds(10))
        let pairing = Task { try await client.pair(with: host.hostID, host: "127.0.0.1", port: host.httpPort, pin: PairingPIN("1234")!) }
        try await host.wait(for: .held)
        host.decide(pin: "1234")
        #expect(try await pairing.value.certificate == mac.certificate)

        let info = try await find(mac, at: host, as: identity).get()
        #expect(info.name == "Studio Mac")
        #expect(info.id == UUID(uuidString: mac.id))
        #expect(info.httpsPort == host.httpsPort)
        #expect(info.localAddress == Data([127, 0, 0, 1]))
        #expect(await host.requests().suffix(2) == ["/serverinfo", "/serverinfo"])
    }

    @Test(.timeLimit(.minutes(1))) func findsTheMacWhereverItMoves() async throws {
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let before = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        let after = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer {
            before.stop()
            after.stop()
        }
        _ = try await find(mac, at: before, as: identity).get()
        before.stop()
        #expect(try await find(mac, at: before, as: identity) == .failure(.notFound))
        _ = try await find(mac, at: after, as: identity).get()
    }

    @Test(.timeLimit(.minutes(1))) func neverShowsThisDeviceToAnotherMacAtTheAddress() async throws {
        // The other Mac claims the paired Mac's ID and would trust this
        // device: only the pinned certificate tells them apart.
        let mac = try SyntheticHost.Mac.make()
        let impostor = try SyntheticHost.Mac.make(id: mac.id)
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(mac: impostor, trusting: [identity.certificate])
        defer { host.stop() }
        #expect(try await find(mac, at: host, as: identity) == .failure(.notFound))
        // The pin failed before this device sent its certificate or its
        // request.
        #expect(await host.clientCertificates().isEmpty)
        #expect(await host.requests() == ["/serverinfo"])
        // Had this device paired with that Mac, its certificate would have
        // arrived.
        _ = try await find(impostor, at: host, as: identity).get()
        #expect(await host.clientCertificates() == [identity.certificate])
    }

    @Test(.timeLimit(.minutes(1))) func checksThePairedMacWhoseIDAnswers() async throws {
        let first = try SyntheticHost.Mac.make(), second = try SyntheticHost.Mac.make(id: otherID)
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(mac: second, trusting: [identity.certificate])
        defer { host.stop() }
        #expect(try await find([first, second], at: host, as: identity).get().id == UUID(uuidString: otherID))
    }

    @Test(.timeLimit(.minutes(1))) func stopsBeforeTLSAtAMacWithAnotherID() async throws {
        // Over TLS this host would pass the pin, but its ID is not the
        // paired Mac's.
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let renamed = SyntheticHost.Mac(key: mac.key, certificate: mac.certificate, id: otherID)
        let host = try await SyntheticHost(mac: renamed, trusting: [identity.certificate])
        defer { host.stop() }
        #expect(try await find(mac, at: host, as: identity) == .failure(.notFound))
        #expect(await host.requests() == ["/serverinfo"])
    }

    @Test(.timeLimit(.minutes(1))) func doesNotFindAMacThatForgotThisDevice() async throws {
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        _ = try await find(mac, at: host, as: identity).get()
        await host.forget(identity.certificate)
        #expect(try await find(mac, at: host, as: identity) == .failure(.notFound))
    }

    @Test(.timeLimit(.minutes(1))) func takesTheNameFromThePinnedReply() async throws {
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(fault: .rewrite(.serverInfo) {
            $0.replacingOccurrences(of: "Studio Mac", with: "Someone Else")
        }, mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        #expect(try await find(mac, at: host, as: identity).get().name == "Studio Mac")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        SyntheticHost.Fault.status(.serverInfo, "404 Not Found"),
        .status(.pairedServerInfo, "404 Not Found"),
        .rewrite(.pairedServerInfo) { $0.replacingOccurrences(of: "02468ace-1357-4bdf-bdef-0123456789ab", with: otherID) },
        .rewrite(.pairedServerInfo) { body in
            body.replacing(/<HttpsPort>(\d+)</) { port in "<HttpsPort>\(Int(port.1)! - 1)<" }
        },
        .rewrite(.pairedServerInfo) { $0.replacingOccurrences(of: "<LocalIP>127.0.0.1<", with: "<LocalIP>127.0.0.2<") },
        .rewrite(.pairedServerInfo) { $0.replacingOccurrences(of: "<PairStatus>1<", with: "<PairStatus>0<") },
    ])
    func doesNotFindAMacWhoseRepliesDisagree(_ fault: SyntheticHost.Fault) async throws {
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(fault: fault, mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        #expect(try await find(mac, at: host, as: identity) == .failure(.notFound))
    }

    @Test(.timeLimit(.minutes(1))) func sendsTheTLSRequestToTheAddressThatAnswered() async throws {
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        // Only a .local name that another machine answers passes the
        // address rule, so this test takes any name.
        _ = try await find(mac, at: host, as: identity, address: "localhost", accepting: AnsweringHost.anyName).get()
        #expect(await host.hostHeaders() == ["localhost:\(host.httpPort)", "127.0.0.1:\(host.httpsPort)"])
    }

    @Test(.timeLimit(.minutes(1))) func stopsBeforeTLSAtANameOtherThanALocalName() async throws {
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        #expect(try await find(mac, at: host, as: identity, address: "localhost") == .failure(.notFound))
        #expect(await host.requests() == ["/serverinfo"])
        #expect(await host.clientCertificates().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func stopsBeforeTLSAtAMacThatServesOnAnotherAddress() async throws {
        // As behind a router that forwards to it, the Mac serves on an
        // address other than the one that answered.
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(fault: .rewrite(.serverInfo) {
            $0.replacingOccurrences(of: "<LocalIP>127.0.0.1<", with: "<LocalIP>192.168.1.20<")
        }, mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        #expect(try await find(mac, at: host, as: identity) == .failure(.notFound))
        #expect(await host.requests() == ["/serverinfo"])
        #expect(await host.clientCertificates().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func doesNotFindAMacWhereNothingListens() async throws {
        let mac = try SyntheticHost.Mac.make()
        let host = try await SyntheticHost(mac: mac)
        host.stop()
        #expect(try await find(mac, at: host, as: try DeviceIdentity.generate()) == .failure(.notFound))
    }

    @Test func refusesAnEmptyAddressOrPortZero() async throws {
        let check = checker(try DeviceIdentity.generate())
        let certificates = [UUID(): Data()]
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.confirm(among: certificates, host: "", port: PairingClient.port)
        } == .failure(.notFound))
        #expect(await outcome { () async throws(HostCheckError) in
            try await check.confirm(among: certificates, host: "127.0.0.1", port: 0)
        } == .failure(.notFound))
    }

    @Test(.timeLimit(.minutes(1))) func cancellingFirstContactsNoHost() async throws {
        let mac = try SyntheticHost.Mac.make()
        let identity = try DeviceIdentity.generate()
        let host = try await SyntheticHost(mac: mac, trusting: [identity.certificate])
        defer { host.stop() }
        let lookup = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await find(mac, at: host, as: identity)
        }
        #expect(try await lookup.value == .failure(.cancelled))
        #expect(await host.requests().isEmpty)
    }

    @Test func tellsWhatEachFailedRequestMeans() {
        let failures: [ExchangeError] = [.connection, .timedOut, .localNetworkDenied, .pinRejected, .invalidReply,
                                         .cancelled, .setup]
        #expect(failures.map(\.whileFinding) == [.notFound, .notFound, .localNetworkDenied, .notFound, .notFound,
                                                  .cancelled, .failed])
    }
}
