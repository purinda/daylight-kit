import DaylightIdentity
import Foundation
import Network
import Testing
@testable import DaylightPairing

/// One request at a time against the synthetic host on loopback.
struct PairingConnectionTests {
    private func get(_ path: String, _ query: [(String, String)] = [], port: UInt16,
                     timeout: Duration = .seconds(10),
                     limit: Int = HTTPExchange.limit) async throws(ExchangeError) -> HTTPExchange.Reply {
        try await HTTPExchange.send(HTTPRequest.get(path, query, host: "127.0.0.1", port: port),
                                    to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
                                    timeout: timeout, limit: limit)
    }

    /// A first pairing request, which the host holds for its owner.
    private func initialRequest() throws -> [(String, String)] {
        let pem = PairingCertificate.pem(try DeviceIdentity.generate().certificate)
        return [("uniqueid", "0123456789abcdef"), ("phrase", "getservercert"),
                ("salt", String(repeating: "ab", count: 16)), ("clientcert", Hex.encode(pem))]
    }

    @Test(.timeLimit(.minutes(1))) func readsTheServerInfoAndTheAddressItCameFrom() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let reply = try await get("/serverinfo", port: host.httpPort)
        #expect(reply.response.status == 200)
        let info = try ServerInfo(HostReply(reply.response.body))
        #expect(info.name == "Studio Mac")
        #expect(info.httpsPort == host.httpsPort)
        guard case .hostPort(.ipv4(let address), let port)? = reply.remote else {
            Issue.record("expected an IPv4 remote endpoint, got \(String(describing: reply.remote))")
            return
        }
        #expect(address.rawValue == Data([127, 0, 0, 1]))
        #expect(port.rawValue == host.httpPort)
    }

    @Test(.timeLimit(.minutes(1))) func refusesRepliesLongerThanTheLimit() async throws {
        // Valid apart from its size: only the limit can refuse it.
        let padding = String(repeating: " ", count: 1024)
        let body = "<root status_code=\"200\"><hostname>Mac</hostname>"
            + "<uniqueid>02468ace-1357-4bdf-bdef-0123456789ab</uniqueid><HttpsPort>1</HttpsPort>\(padding)</root>"
        let host = try await SyntheticHost(fault: .body(.serverInfo, body))
        defer { host.stop() }
        let length = SyntheticHost.response("200 OK", body).count
        _ = try await get("/serverinfo", port: host.httpPort, limit: length)
        await #expect(throws: ExchangeError.invalidReply) {
            try await get("/serverinfo", port: host.httpPort, limit: length - 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func refusesRepliesLargerThanTheDefaultLimit() async throws {
        let padding = String(repeating: " ", count: HTTPExchange.limit)
        let body = "<root status_code=\"200\"><hostname>Mac</hostname>"
            + "<uniqueid>02468ace-1357-4bdf-bdef-0123456789ab</uniqueid><HttpsPort>1</HttpsPort>\(padding)</root>"
        let host = try await SyntheticHost(fault: .body(.serverInfo, body))
        defer { host.stop() }
        await #expect(throws: ExchangeError.invalidReply) { try await get("/serverinfo", port: host.httpPort) }
    }

    @Test(.timeLimit(.minutes(1))) func refusesHeadersThatNeverEnd() async throws {
        // No blank line ever comes, so only the limit can end the read.
        let endless = Data(repeating: UInt8(ascii: "A"), count: HTTPExchange.limit + 1024)
        let host = try await SyntheticHost(fault: .raw(.serverInfo, endless))
        defer { host.stop() }
        await #expect(throws: ExchangeError.invalidReply) { try await get("/serverinfo", port: host.httpPort) }
    }

    @Test(.timeLimit(.minutes(1))) func reportsATruncatedReplyAsAFailedConnection() async throws {
        let truncated = SyntheticHost.response("200 OK", "<root status_code=\"200\"/>").dropLast(3)
        let host = try await SyntheticHost(fault: .raw(.serverInfo, Data(truncated)))
        defer { host.stop() }
        await #expect(throws: ExchangeError.connection) { try await get("/serverinfo", port: host.httpPort) }
    }

    @Test(.timeLimit(.minutes(1))) func reportsAConnectionClosedWithoutAReplyAsFailed() async throws {
        let host = try await SyntheticHost(fault: .raw(.serverInfo, Data()))
        defer { host.stop() }
        await #expect(throws: ExchangeError.connection) { try await get("/serverinfo", port: host.httpPort) }
    }

    @Test(.timeLimit(.minutes(1))) func reportsAClosedPortAsAFailedConnection() async throws {
        let host = try await SyntheticHost()
        host.stop()
        await #expect(throws: ExchangeError.connection) { try await get("/serverinfo", port: host.httpPort) }
    }

    @Test(.timeLimit(.minutes(1))) func givesUpOnAHeldRequestAtItsDeadlineAndClosesIt() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let query = try initialRequest()
        // Long enough for the request to reach the host on a busy machine.
        await #expect(throws: ExchangeError.timedOut) {
            try await get("/pair", query, port: host.httpPort, timeout: .seconds(2))
        }
        try await host.wait(for: .withdrawn)
        #expect(await host.history() == [.held, .withdrawn])
    }

    @Test(.timeLimit(.minutes(1))) func cancellingClosesAHeldRequest() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let query = try initialRequest()
        let request = Task { try await get("/pair", query, port: host.httpPort) }
        try await host.wait(for: .held)
        request.cancel()
        let result = await request.result
        #expect(throws: ExchangeError.cancelled) { try result.get() }
        try await host.wait(for: .withdrawn)
    }

    @Test(.timeLimit(.minutes(1))) func keepsAHeldRequestOpenUntilTheHostAnswers() async throws {
        let host = try await SyntheticHost()
        defer { host.stop() }
        let query = try initialRequest()
        async let reply = get("/pair", query, port: host.httpPort)
        try await host.wait(for: .held)
        // A request that ended the connection's write side would be
        // withdrawn by now, before another request's round trip ends.
        _ = try await get("/serverinfo", port: host.httpPort)
        #expect(await host.history() == [.held])
        host.decide(pin: nil)
        let body = try await reply.response.body
        #expect(throws: PairingError.declined) { try HostReply(body).accepted() }
        #expect(await host.history() == [.held])
    }

    /// A new device: its TLS identity and its certificate.
    private func makeDevice() throws -> (tls: SecIdentity, certificate: Data) {
        let identity = try DeviceIdentity.generate()
        return (try identity.tlsIdentity(), identity.certificate)
    }

    /// `/serverinfo` over the host's TLS listener, presenting `device` and
    /// accepting only the host's certificate.
    private func pairedServerInfo(_ host: SyntheticHost,
                                  as device: SecIdentity) async throws(ExchangeError) -> HTTPExchange.Reply {
        try await HTTPExchange.send(HTTPRequest.get("/serverinfo", [], host: "127.0.0.1", port: host.httpsPort),
                                    to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: host.httpsPort)!),
                                    tls: PinnedTLS(identity: device, server: host.certificate), timeout: .seconds(10))
    }

    @Test(.timeLimit(.minutes(1))) func readsWhatTheMacTellsADeviceItTrusts() async throws {
        let device = try makeDevice()
        let host = try await SyntheticHost(trusting: [device.certificate])
        defer { host.stop() }
        let reply = try await pairedServerInfo(host, as: device.tls)
        #expect(reply.response.status == 200)
        let info = try PairedServerInfo(HostReply(reply.response.body))
        #expect(info.name == "Studio Mac")
        #expect(info.id == UUID(uuidString: host.id))
        #expect(info.httpsPort == host.httpsPort)
        #expect(info.localAddress == Data([127, 0, 0, 1]))
    }

    @Test(.timeLimit(.minutes(1))) func theMacTurnsAwayADeviceItDoesNotTrust() async throws {
        let device = try makeDevice()
        let host = try await SyntheticHost(trusting: [device.certificate])
        defer { host.stop() }
        let stranger = try makeDevice()
        await #expect(throws: ExchangeError.connection) { try await pairedServerInfo(host, as: stranger.tls) }
        _ = try await pairedServerInfo(host, as: device.tls)
        await host.forget(device.certificate)
        await #expect(throws: ExchangeError.connection) { try await pairedServerInfo(host, as: device.tls) }
        // The host read neither refused request.
        #expect(await host.requests() == ["/serverinfo"])
    }

    /// Loopback stands in for the mobile network, which no Mac or simulator
    /// has: a connection that may use neither has no way to 127.0.0.1.
    @Test(.timeLimit(.minutes(1))) func failsAtOnceRatherThanUseTheMobileNetwork() async throws {
        let host = NWEndpoint.hostPort(host: "127.0.0.1", port: 47_989)
        let allowed = HTTPExchange.connection(to: host, tls: nil, tcp: .init()).parameters
        #expect(allowed.prohibitedInterfaceTypes == [.cellular])
        let parameters = allowed.copy()
        parameters.prohibitedInterfaceTypes = [.cellular, .loopback]
        let (state, path) = await settled(NWConnection(to: host, using: parameters))
        // Not that nothing listens there, which also fails at once.
        #expect(path?.status == .unsatisfied && path?.unsatisfiedReason == .notAvailable)
        #expect(HTTPExchange.reaction(to: state, pinRejected: false, localNetworkDenied: false) == .fail(.connection))
    }

    @Test func waitsOnlyForLocalNetworkAccess() {
        func reaction(_ state: NWConnection.State, pinRejected: Bool = false,
                      denied: Bool = false) -> HTTPExchange.Reaction {
            HTTPExchange.reaction(to: state, pinRejected: pinRejected, localNetworkDenied: denied)
        }
        let refused = NWError.posix(.ECONNREFUSED)
        #expect(reaction(.ready) == .send)
        #expect(reaction(.preparing) == .none)
        // While the system asks the user, or access is off, keep waiting.
        #expect(reaction(.waiting(refused), denied: true) == .none)
        #expect(reaction(.waiting(refused)) == .fail(.connection))
        #expect(reaction(.failed(refused)) == .fail(.connection))
        #expect(reaction(.failed(refused), denied: true) == .fail(.localNetworkDenied))
        #expect(reaction(.failed(.tls(errSSLBadCert)), pinRejected: true) == .fail(.pinRejected))
        #expect(reaction(.waiting(refused), pinRejected: true, denied: true) == .fail(.pinRejected))
        #expect(reaction(.cancelled) == .fail(.cancelled))
        // A deadline that passes while access is still denied says so.
        #expect(HTTPExchange.expiry(localNetworkDenied: true) == .localNetworkDenied)
        #expect(HTTPExchange.expiry(localNetworkDenied: false) == .timedOut)
    }
}

/// The first state in which `connection` is of use or stuck, and its path.
private func settled(_ connection: NWConnection) async -> (state: NWConnection.State, path: NWPath?) {
    defer { connection.cancel() }
    let (states, report) = AsyncStream.makeStream(of: NWConnection.State.self)
    connection.stateUpdateHandler = { report.yield($0) }
    connection.start(queue: DispatchQueue(label: "settled"))
    let state = await states.first { $0 != .setup && $0 != .preparing } ?? .cancelled
    return (state, connection.currentPath)
}
