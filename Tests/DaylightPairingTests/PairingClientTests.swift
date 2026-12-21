import DaylightIdentity
import Foundation
import Testing
@testable import DaylightPairing

/// Runs `body`, keeping its typed error.
private func outcome(_ body: () async throws(PairingError) -> PairedHost) async -> Result<PairedHost, PairingError> {
    do throws(PairingError) { return .success(try await body()) } catch { return .failure(error) }
}

private func reply(_ fields: String, paired: Int = 1) -> String {
    "<root status_code=\"200\"><paired>\(paired)</paired>\(fields)</root>"
}

/// A `/serverinfo` reply, valid until a test breaks it in one way.
private func serverInfo(id: String? = "02468ace-1357-4bdf-bdef-0123456789ab", port: String? = "1",
                        localIP: String? = "127.0.0.1", padding: String = "") -> String {
    "<root status_code=\"200\"><hostname>Mac</hostname>" + (id.map { "<uniqueid>\($0)</uniqueid>" } ?? "")
        + (port.map { "<HttpsPort>\($0)</HttpsPort>" } ?? "")
        + (localIP.map { "<LocalIP>\($0)</LocalIP>" } ?? "") + padding + "</root>"
}

/// The ID of another Mac.
private let otherID = "13579bdf-0246-4ace-8bdf-0123456789ab"

/// Whole pairings against the synthetic host on loopback, each ending one
/// way.
struct PairingClientTests {
    private static let pin = PairingPIN("1234")!

    /// A client with the address rule the app gets, unless a test takes
    /// another.
    private func client(_ identity: DeviceIdentity, approvalWindow: Duration = .seconds(30),
                        accepting: (@Sendable (AnsweringHost) -> Bool)? = nil) -> PairingClient {
        guard let accepting else {
            return PairingClient(identity: identity, approvalWindow: approvalWindow, requestTimeout: .seconds(10))
        }
        return PairingClient(identity: identity, approvalWindow: approvalWindow, requestTimeout: .seconds(10),
                             accepting: accepting)
    }

    /// Pairs with `host`, and answers on the Mac with `pin`, or Decline
    /// for nil, once the request waits there.
    private func run(_ host: SyntheticHost, as identity: DeviceIdentity, answer pin: String?,
                     address: String = "127.0.0.1",
                     accepting: (@Sendable (AnsweringHost) -> Bool)? = nil)
        async throws -> Result<PairedHost, PairingError> {
        let client = client(identity, accepting: accepting)
        let pairing = Task {
            await outcome { () async throws(PairingError) in
                try await client.pair(with: host.hostID, host: address, port: host.httpPort, pin: Self.pin)
            }
        }
        try await host.wait(for: .held)
        host.decide(pin: pin)
        return await pairing.value
    }

    /// The waiting request was withdrawn once: by its connection closing
    /// or by `/unpair`, whichever the host read first.
    private func expectWithdrawn(_ host: SyntheticHost) async {
        let history = await host.history()
        #expect(history.count == 2 && history.first == .held
                && [SyntheticHost.Event.withdrawn, .unpaired].contains(history.last), "\(history)")
        #expect(await host.isIdle())
        #expect(await host.requests().last == "/unpair")
    }

    @Test(.timeLimit(.minutes(1))) func pairsAndPinsTheHostsCertificate() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let identity = try DeviceIdentity.generate()
        let paired = try await run(host, as: identity, answer: "1234").get()
        #expect(paired.certificate == host.certificate)
        #expect(paired.pairID == PairID.derive(hostCertificate: host.certificate,
                                               clientCertificate: identity.certificate))
        #expect(paired.hostID == UUID(uuidString: "02468ace-1357-4bdf-bdef-0123456789ab"))
        #expect(paired.name == "Studio Mac")
        #expect(paired.address == HostAddress(host: "127.0.0.1", port: host.httpPort, lastIPv4: "127.0.0.1"))
        #expect(await host.history() == [.held, .trusted(identity.certificate)])
        // Once paired, it asks the Mac over TLS what the Mac tells a device
        // it trusts.
        #expect(await host.requests() == ["/serverinfo", "/pair", "/pair", "/pair", "/pair", "/pair", "/serverinfo"])
        #expect(await host.clientCertificates() == [identity.certificate, identity.certificate])
        #expect(await host.isIdle())
    }

    @Test(.timeLimit(.minutes(1))) func takesTheMacsNameFromWhatItSaysOverTLS() async throws {
        let host = try await SyntheticHost(fault: .rewrite(.serverInfo) {
            $0.replacingOccurrences(of: "Studio Mac", with: "Someone Else")
        })
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: "1234").get().name == "Studio Mac")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        SyntheticHost.Fault.status(.pairedServerInfo, "404 Not Found"),
        // What the Mac says to a device it does not trust.
        .body(.pairedServerInfo, #"<root status_code="401"/>"#),
        .rewrite(.pairedServerInfo) { $0.replacingOccurrences(of: "02468ace-1357-4bdf-bdef-0123456789ab", with: otherID) },
        .rewrite(.pairedServerInfo) { $0.replacingOccurrences(of: "<PairStatus>1", with: "<PairStatus>0") },
        .rewrite(.pairedServerInfo) { $0.replacingOccurrences(of: "<DaylightHostVersion>1</DaylightHostVersion>", with: "") },
        .rewrite(.pairedServerInfo) { $0.replacingOccurrences(of: "<DaylightHostVersion>1", with: "<DaylightHostVersion>2") },
        // Another TLS port, or another address than the one that answered.
        .rewrite(.pairedServerInfo) { body in
            body.replacing(/<HttpsPort>(\d+)</) { port in "<HttpsPort>\(Int(port.1)! - 1)<" }
        },
        .rewrite(.pairedServerInfo) { $0.replacingOccurrences(of: "<LocalIP>127.0.0.1<", with: "<LocalIP>192.168.1.20<") },
    ])
    func refusesAMacThatDoesNotConfirmThePairing(_ fault: SyntheticHost.Fault) async throws {
        let host = try await SyntheticHost(fault: fault)
        defer { host.stop() }
        let identity = try DeviceIdentity.generate()
        // No pairing comes back, so this device has nothing to save.
        #expect(try await run(host, as: identity, answer: "1234") == .failure(.unverified))
        // The Mac keeps the pairing: withdrawing only cancels a waiting
        // request.
        #expect(await host.history() == [.held, .trusted(identity.certificate)])
        #expect(await host.requests().suffix(2) == ["/serverinfo", "/unpair"])
        #expect(await host.isIdle())
    }

    @Test(.timeLimit(.minutes(1))) func reportsAMacThatStopsAnsweringOnceItHasPaired() async throws {
        let host = try await SyntheticHost(fault: .raw(.pairedServerInfo, Data()))
        defer { host.stop() }
        let identity = try DeviceIdentity.generate()
        #expect(try await run(host, as: identity, answer: "1234") == .failure(.unreachable))
        #expect(await host.history() == [.held, .trusted(identity.certificate)])
        #expect(await host.requests().suffix(2) == ["/serverinfo", "/unpair"])
    }

    @Test(.timeLimit(.minutes(1))) func sendsEveryStepToTheAddressThatFirstAnswered() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        // Only a .local name that another machine answers passes the
        // address rule, so this test takes any name.
        let paired = try await run(host, as: try DeviceIdentity.generate(), answer: "1234", address: "localhost",
                                   accepting: AnsweringHost.anyName).get()
        // It keeps the name as given, and the address that answered.
        #expect(paired.address == HostAddress(host: "localhost", port: host.httpPort, lastIPv4: "127.0.0.1"))
        let http = "127.0.0.1:\(host.httpPort)", https = "127.0.0.1:\(host.httpsPort)"
        #expect(await host.hostHeaders() == ["localhost:\(host.httpPort)", http, http, http, http, https, https])
    }

    @Test(.timeLimit(.minutes(1))) func refusesANameThatLeadsToThisDeviceBeforeThePIN() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let client = client(try DeviceIdentity.generate())
        let result = await outcome { () async throws(PairingError) in
            try await client.pair(with: host.hostID, host: "localhost", port: host.httpPort, pin: Self.pin)
        }
        #expect(result == .failure(.noHost))
        // The Mac never held a request, so nobody was asked for the PIN.
        #expect(await host.requests() == ["/serverinfo"])
        #expect(await host.history().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func pairsWithTheMacWhereBonjourFoundIt() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let client = client(try DeviceIdentity.generate())
        let found = try DiscoveredHost(service: BonjourService(name: "Studio Mac"), host: "127.0.0.1",
                                       port: host.httpPort, txt: Data([0]))
        let pairing = Task {
            await outcome { () async throws(PairingError) in
                try await client.pair(with: host.hostID, at: found, pin: Self.pin)
            }
        }
        try await host.wait(for: .held)
        host.decide(pin: "1234")
        let paired = try await pairing.value.get()
        #expect(paired.hostID == host.hostID)
        #expect(paired.address == HostAddress(host: "127.0.0.1", port: host.httpPort, lastIPv4: "127.0.0.1"))
    }

    @Test(.timeLimit(.minutes(1))) func refusesAnotherHostAtTheAddressBeforeThePIN() async throws {
        // The Mac named was found at this address, but another host answers
        // there now.
        let host = try await SyntheticHost()
        defer { host.stop() }
        let client = client(try DeviceIdentity.generate())
        let result = await outcome { () async throws(PairingError) in
            try await client.pair(with: UUID(uuidString: otherID)!, host: "127.0.0.1", port: host.httpPort,
                                  pin: Self.pin)
        }
        #expect(result == .failure(.noHost))
        // Its owner was never asked for the PIN.
        #expect(await host.requests() == ["/serverinfo"])
        #expect(await host.history().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func refusesAMacThatServesOnAnotherAddressBeforeThePIN() async throws {
        // As behind a router that forwards to it, the Mac serves on an
        // address other than the one that answered.
        let host = try await SyntheticHost(fault: .rewrite(.serverInfo) {
            $0.replacingOccurrences(of: "<LocalIP>127.0.0.1<", with: "<LocalIP>192.168.1.20<")
        })
        defer { host.stop() }
        let client = client(try DeviceIdentity.generate())
        let result = await outcome { () async throws(PairingError) in
            try await client.pair(with: host.hostID, host: "127.0.0.1", port: host.httpPort, pin: Self.pin)
        }
        #expect(result == .failure(.noHost))
        #expect(await host.requests() == ["/serverinfo"])
        #expect(await host.history().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func reportsADeclineOnTheMac() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: nil) == .failure(.declined))
        #expect(await host.history() == [.held])
        #expect(await host.requests() == ["/serverinfo", "/pair", "/unpair"])
    }

    @Test(.timeLimit(.minutes(1))) func reportsTheMacEndingTheExchangeAfterApproval() async throws {
        let host = try await SyntheticHost(fault: .body(.proof, reply("", paired: 0)))
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: "1234") == .failure(.declined))
    }

    @Test(.timeLimit(.minutes(1))) func expiresWhenNobodyAnswersOnTheMacInTime() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        // Long enough for the request to reach the host on a busy machine.
        let client = client(try DeviceIdentity.generate(), approvalWindow: .seconds(2))
        let result = await outcome { () async throws(PairingError) in
            try await client.pair(with: host.hostID, host: "127.0.0.1", port: host.httpPort, pin: Self.pin)
        }
        #expect(result == .failure(.expired))
        await expectWithdrawn(host)
    }

    @Test(.timeLimit(.minutes(1))) func expiresWhenTheMacsDeadlinePasses() async throws {
        let host = try await SyntheticHost(fault: .body(.challenge, #"<root status_code="408"/>"#))
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: "1234") == .failure(.expired))
        #expect(await host.history() == [.held, .unpaired])
    }

    @Test(.timeLimit(.minutes(1))) func reportsAPINMistypedOnTheMacAndWithdraws() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: "4321") == .failure(.wrongPIN))
        // This device stops before it reveals its own secret.
        #expect(await host.requests() == ["/serverinfo", "/pair", "/pair", "/pair", "/unpair"])
        #expect(await host.history() == [.held, .unpaired])
        #expect(await host.isIdle())
    }

    @Test(.timeLimit(.minutes(1))) func reportsAMacBusyWithAnotherDevice() async throws {
        let host = try await SyntheticHost(fault: .body(.certificate, #"<root status_code="409"/>"#))
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: "1234") == .failure(.busy))
        #expect(await host.history() == [.held, .unpaired])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        SyntheticHost.Fault.raw(.challenge, Data()),
        .raw(.secret, SyntheticHost.response("200 OK", reply("<pairingsecret>00</pairingsecret>")).dropLast(5)),
    ])
    func reportsAMacThatStopsAnsweringMidExchange(_ fault: SyntheticHost.Fault) async throws {
        let host = try await SyntheticHost(fault: fault)
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: "1234") == .failure(.unreachable))
        #expect(await host.history() == [.held, .unpaired])
    }

    @Test(.timeLimit(.minutes(1))) func refusesASecretNotSignedByTheMacsCertificate() async throws {
        let host = try await SyntheticHost(fault: .secretSignedByAnotherKey)
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: "1234") == .failure(.unverified))
        // This device stops before it reveals its own secret.
        #expect(await host.requests() == ["/serverinfo", "/pair", "/pair", "/pair", "/unpair"])
        #expect(await host.history() == [.held, .unpaired])
    }

    @Test(.timeLimit(.minutes(1))) func refusesASignatureShorterThanTheMacsKey() async throws {
        // The system verifies this signature, but a Mac always sends one
        // as long as its key.
        let host = try await SyntheticHost(fault: .signatureWithoutLeadingZero)
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: "1234") == .failure(.unverified))
        #expect(await host.requests() == ["/serverinfo", "/pair", "/pair", "/pair", "/unpair"])
        #expect(await host.history() == [.held, .unpaired])
    }

    @Test(.timeLimit(.minutes(1))) func refusesATLSListenerWithAnotherCertificate() async throws {
        let host = try await SyntheticHost(fault: .anotherTLSCertificate)
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: "1234") == .failure(.unverified))
        // The host never saw the TLS request, so it never trusted this device.
        #expect(await host.history() == [.held, .unpaired])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        SyntheticHost.Fault.body(.certificate, reply("<plaincert>zz</plaincert>")),
        .body(.certificate, reply("<plaincert>\(SyntheticHost.hex(Data(SyntheticHost.pem(Data(0..<200)).utf8)))</plaincert>")),
        .body(.certificate, reply("")),
        .body(.challenge, reply("<challengeresponse>\(String(repeating: "ab", count: 32))</challengeresponse>")),
        .body(.secret, reply("<pairingsecret>\(String(repeating: "ab", count: 16 + 255))</pairingsecret>")),
        .body(.challenge, #"<root status_code="401"/>"#),
        .body(.challenge, reply("", paired: 2)),
        .raw(.challenge, SyntheticHost.response("200 OK", reply(String(repeating: " ", count: HTTPExchange.limit)))),
        .raw(.challenge, Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)),
        // Says paired, but not with HTTP's 200.
        .raw(.confirm, SyntheticHost.response("404 Not Found", reply(""))),
    ])
    func refusesRepliesThatBreakTheProtocol(_ fault: SyntheticHost.Fault) async throws {
        let host = try await SyntheticHost(fault: fault)
        defer { host.stop() }
        #expect(try await run(host, as: try DeviceIdentity.generate(), answer: "1234") == .failure(.unverified))
        #expect(await host.requests().last == "/unpair")
        #expect(await host.isIdle())
    }

    @Test(.timeLimit(.minutes(1))) func reportsNoHostWhereNothingListens() async throws {
        let host = try await SyntheticHost()
        host.stop()
        let client = client(try DeviceIdentity.generate())
        let result = await outcome { () async throws(PairingError) in
            try await client.pair(with: host.hostID, host: "127.0.0.1", port: host.httpPort, pin: Self.pin)
        }
        #expect(result == .failure(.noHost))
    }

    @Test func breaksAServerInfoThatIsOtherwiseValid() throws {
        #expect(try ServerInfo(HostReply(Data(serverInfo().utf8))).httpsPort == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        SyntheticHost.Fault.body(.serverInfo, #"<root status_code="404"/>"#),
        .body(.serverInfo, serverInfo(port: nil)),
        .body(.serverInfo, serverInfo(port: "0")),
        .body(.serverInfo, serverInfo(port: "65536")),
        .body(.serverInfo, serverInfo(id: nil)),
        .body(.serverInfo, serverInfo(id: "Studio")),
        .body(.serverInfo, serverInfo(localIP: nil)),
        .body(.serverInfo, serverInfo(localIP: "Studio")),
        .body(.serverInfo, serverInfo(padding: String(repeating: " ", count: ServerInfo.limit))),
        .raw(.serverInfo, SyntheticHost.response("404 Not Found", serverInfo())),
        .raw(.serverInfo, Data("SSH-2.0-OpenSSH_9.6\r\n".utf8)),
    ])
    func reportsNoHostWhereSomethingElseAnswers(_ fault: SyntheticHost.Fault) async throws {
        let host = try await SyntheticHost(fault: fault)
        defer { host.stop() }
        let client = client(try DeviceIdentity.generate())
        let result = await outcome { () async throws(PairingError) in
            try await client.pair(with: host.hostID, host: "127.0.0.1", port: host.httpPort, pin: Self.pin)
        }
        #expect(result == .failure(.noHost))
        #expect(await host.requests() == ["/serverinfo"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["::1", "[::1]", "fd00::20", "fe80::1%en0", "[fe80::1%en0]", "127.0.0.01"])
    func contactsNoHostAtAnAddressNoneCanAnswerAt(_ address: String) async throws {
        // Were the address contacted, the cancelled task would end that
        // first, as `cancellingFirstContactsNoHost` shows.
        let client = PairingClient(identity: try DeviceIdentity.generate())
        let pairing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await outcome { () async throws(PairingError) in
                try await client.pair(with: UUID(uuidString: otherID)!, host: address, pin: Self.pin)
            }
        }
        #expect(await pairing.value == .failure(.noHost))
    }

    @Test func refusesAnEmptyAddressOrPortZero() async throws {
        let client = PairingClient(identity: try DeviceIdentity.generate())
        #expect(await outcome { () async throws(PairingError) in
            try await client.pair(with: UUID(uuidString: otherID)!, host: "", pin: Self.pin)
        } == .failure(.noHost))
        #expect(await outcome { () async throws(PairingError) in
            try await client.pair(with: UUID(uuidString: otherID)!, host: "127.0.0.1", port: 0, pin: Self.pin)
        } == .failure(.noHost))
    }

    @Test(.timeLimit(.minutes(1))) func cancellingWithdrawsTheWaitingRequest() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let client = client(try DeviceIdentity.generate())
        let pairing = Task {
            await outcome { () async throws(PairingError) in
                try await client.pair(with: host.hostID, host: "127.0.0.1", port: host.httpPort, pin: Self.pin)
            }
        }
        try await host.wait(for: .held)
        pairing.cancel()
        #expect(await pairing.value == .failure(.cancelled))
        await expectWithdrawn(host)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingFirstContactsNoHost() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let client = client(try DeviceIdentity.generate())
        let pairing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await outcome { () async throws(PairingError) in
                try await client.pair(with: host.hostID, host: "127.0.0.1", port: host.httpPort, pin: Self.pin)
            }
        }
        #expect(await pairing.value == .failure(.cancelled))
        #expect(await host.requests().isEmpty)
    }

    @Test func tellsWhatEachFailedRequestMeans() {
        let failures: [ExchangeError] = [.connection, .timedOut, .localNetworkDenied, .pinRejected, .invalidReply,
                                         .cancelled, .setup]
        // Before the host answers, nothing at the address speaks the protocol.
        #expect(failures.map(\.beforeHost) == [.noHost, .noHost, .localNetworkDenied, .noHost, .noHost,
                                                .cancelled, .failed])
        // Afterwards the host was there. Running out of time means what the step says.
        #expect(failures.map { $0.duringExchange(timedOut: .expired) } == [
            .unreachable, .expired, .localNetworkDenied, .unverified, .unverified, .cancelled, .failed,
        ])
        #expect(ExchangeError.timedOut.duringExchange(timedOut: .unreachable) == .unreachable)
    }
}
