@testable import DaylightDirect
import DaylightIdentity
import Foundation
import Network
import Testing

/// Asking a host on this network where to connect. Where a test replaces
/// requests, a slow machine may replace one before its answer is read, so
/// the test allows many and the host answers every one from the one it needs.
struct LocalWakeTests {
    private static let hostID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    /// Longer than any test, so that what follows it never happens.
    private static let never = Duration.seconds(600)
    private let hostIdentity: DeviceIdentity
    private let deviceIdentity: DeviceIdentity
    private let host: PeerSigner
    private let device: PeerSigner

    init() throws {
        hostIdentity = try DeviceIdentity.generate(commonName: "Host")
        deviceIdentity = try DeviceIdentity.generate(commonName: "Device")
        host = try PeerSigner(identity: hostIdentity, peerCertificate: deviceIdentity.certificate, role: .host)
        device = try PeerSigner(identity: deviceIdentity, peerCertificate: hostIdentity.certificate, role: .client)
    }

    private func ask(_ port: SyntheticWakePort, repeats: Duration = never, patience: Duration = never,
                     requests: Int = 3) async throws(DirectConnectionError) -> LocalWake.Offer {
        try await LocalWake.ask(Self.hostID, at: .loopback, port: port.port, as: device,
                                timing: .init(repeats: repeats, patience: patience, requests: requests))
    }

    @Test(.timeLimit(.minutes(1))) func hearsWhereTheHostListens() async throws {
        let before = ContinuousClock.now
        let port = try SyntheticWakePort { [host] in [try? host.answer($0, port: 50_000)].compactMap { $0 } }
        let offer = try await ask(port)
        #expect(offer.host == .hostPort(host: .ipv4(.loopback), port: 50_000))
        #expect(offer.local == .hostPort(host: .ipv4(.loopback), port: .any))
        // Six seconds from when it was sent, which was after `before`.
        #expect(offer.expires >= before + .seconds(6) && offer.expires <= ContinuousClock.now + .seconds(6))
        // One request was enough: this host's, signed by this device.
        let arrival = try #require(port.received.first)
        #expect(port.received.count == 1)
        let request = try WakeRequest(wire: arrival.wire)
        try request.verify(host: Self.hostID, now: Date(), verifier: host.verifier)
    }

    @Test(.timeLimit(.minutes(1))) func repeatsOneRequestFromOnePortUntilItIsAnswered() async throws {
        let port = try SyntheticWakePort { [host] arrival in
            arrival.copy < 4 ? [] : [try? host.answer(arrival, port: 50_001)].compactMap { $0 }
        }
        #expect(try await ask(port, repeats: .milliseconds(5)).host == .hostPort(host: "127.0.0.1", port: 50_001))
        let received = port.received
        #expect(received.count >= 4)
        #expect(Set(received.map(\.wire)).count == 1 && Set(received.map(\.source)).count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func asksAgainWithANewRequestWhenOneStaysUnanswered() async throws {
        let port = try SyntheticWakePort { [host] arrival in
            arrival.request < 3 ? [] : [try? host.answer(arrival, port: 50_002)].compactMap { $0 }
        }
        let offer = try await ask(port, patience: .milliseconds(50), requests: 200)
        #expect(offer.host == .hostPort(host: "127.0.0.1", port: 50_002))
        let received = port.received
        #expect(received.count >= 3 && Set(received.map(\.nonce)).count == received.count)
    }

    @Test(.timeLimit(.minutes(1))) func givesUpOnAHostThatNeverAnswers() async throws {
        let port = try SyntheticWakePort { _ in [] }
        await #expect(throws: DirectConnectionError.noAnswer) {
            try await ask(port, patience: .milliseconds(500))
        }
        #expect(port.received.count == 3)
    }

    @Test(.timeLimit(.minutes(1))) func givesUpWhereNothingListens() async throws {
        // The system refuses datagrams to a port once it is closed.
        var port: SyntheticWakePort? = try SyntheticWakePort { _ in [] }
        let closed = try #require(port?.port)
        port = nil
        await #expect(throws: DirectConnectionError.noAnswer) {
            try await LocalWake.ask(Self.hostID, at: .loopback, port: closed, as: device,
                                    timing: .init(repeats: .milliseconds(5), patience: .milliseconds(20), requests: 2))
        }
    }

    @Test(.timeLimit(.minutes(1))) func ignoresEveryAnswerThatIsNotTheHostsToThisRequest() async throws {
        let stranger = try PeerSigner(identity: .generate(), peerCertificate: deviceIdentity.certificate, role: .host)
        let port = try SyntheticWakePort { [host, device] arrival in
            let good = try! host.answer(arrival, port: 50_003)
            return try! [
                Data([1]), good.dropLast(), good + Data([0]), arrival.wire,
                stranger.answer(arrival, port: 6_001),
                device.answer(arrival, port: 6_002),
                host.answer(arrival, port: 6_003, hostID: Data(repeating: 7, count: 16)),
                host.answer(arrival, port: 6_004, nonce: Data(repeating: 7, count: 16)),
                host.answer(arrival, port: 0),
                good,
            ]
        }
        #expect(try await ask(port).host == .hostPort(host: "127.0.0.1", port: 50_003))
    }

    /// An empty datagram ends all reading on the connection it reaches.
    @Test(.timeLimit(.minutes(1))) func anEmptyDatagramCostsOnlyOneRequest() async throws {
        let port = try SyntheticWakePort { [host] arrival in
            let answer = try! host.answer(arrival, port: 50_005)
            return arrival.request < 3 ? [Data(), answer] : [answer]
        }
        let offer = try await ask(port, patience: .milliseconds(50), requests: 200)
        #expect(offer.host == .hostPort(host: "127.0.0.1", port: 50_005))
        #expect(port.received.count >= 3)
    }

    @Test(.timeLimit(.minutes(1))) func ignoresTheAnswerToARequestItHasReplaced() async throws {
        let first = Kept()
        let port = try SyntheticWakePort { [host] arrival in
            // The host is slow: its first answer comes after the second
            // request, when it no longer listens on that port.
            guard arrival.request > 1 else {
                first.keep(try! host.answer(arrival, port: 6_005))
                return []
            }
            return [first.kept, try! host.answer(arrival, port: 50_004)]
        }
        let offer = try await ask(port, patience: .milliseconds(50), requests: 200)
        #expect(offer.host == .hostPort(host: "127.0.0.1", port: 50_004))
    }

    @Test(.timeLimit(.minutes(1))) func cancellingStopsAsking() async throws {
        let (heard, hear) = AsyncStream.makeStream(of: Void.self)
        let port = try SyntheticWakePort { _ in hear.yield(); return [] }
        let asking = Task { () -> DirectConnectionError? in
            do throws(DirectConnectionError) { _ = try await ask(port) } catch { return error }
            return nil
        }
        for await _ in heard { break }
        asking.cancel()
        #expect(await asking.value == .cancelled)
        // One already cancelled sends nothing.
        let late = Task { () -> DirectConnectionError? in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(DirectConnectionError) { _ = try await ask(port) } catch { return error }
            return nil
        }
        #expect(await late.value == .cancelled)
        #expect(port.received.count == 1)
    }

    @Test func asksNoAddressThatIsNotOneMachines() async throws {
        for address in ["0.0.0.0", "255.255.255.255", "224.0.0.251", "239.255.255.250"] {
            await #expect(throws: DirectConnectionError.unreachable, "\(address)") {
                try await LocalWake.ask(Self.hostID, at: #require(IPv4Address(address)), as: device)
            }
        }
        await #expect(throws: DirectConnectionError.unreachable) {
            try await LocalWake.ask(Self.hostID, at: .loopback, port: 0, as: device)
        }
    }

    /// Loopback stands in for the mobile network, which no Mac or simulator
    /// has: a connection that may use neither has no way to 127.0.0.1.
    @Test(.timeLimit(.minutes(1))) func failsAtOnceRatherThanUseTheMobileNetwork() async throws {
        let allowed = LocalWake.connection(to: .loopback, port: 47_989).parameters
        #expect(allowed.prohibitedInterfaceTypes == [.cellular])
        let parameters = allowed.copy()
        parameters.prohibitedInterfaceTypes = [.cellular, .loopback]
        let (state, path) = await settled(NWConnection(host: "127.0.0.1", port: 47_989, using: parameters))
        // Not that nothing listens there, which also fails at once.
        #expect(path?.status == .unsatisfied && path?.unsatisfiedReason == .notAvailable)
        #expect(LocalWake.reaction(to: state, localNetworkDenied: false) == .fail(.unreachable))
    }

    @Test func waitsOnlyForLocalNetworkAccess() {
        let down = NWError.posix(.ENETDOWN)
        #expect(LocalWake.reaction(to: .ready, localNetworkDenied: false) == .ask)
        #expect(LocalWake.reaction(to: .waiting(down), localNetworkDenied: true) == .none)
        #expect(LocalWake.reaction(to: .waiting(down), localNetworkDenied: false) == .fail(.unreachable))
        #expect(LocalWake.reaction(to: .failed(down), localNetworkDenied: true) == .fail(.localNetworkDenied))
        #expect(LocalWake.reaction(to: .failed(down), localNetworkDenied: false) == .fail(.unreachable))
        for state in [NWConnection.State.setup, .preparing] {
            #expect(LocalWake.reaction(to: state, localNetworkDenied: false) == .none)
        }
        // As the host's own times allow: it listens for six seconds, and
        // takes at most sixteen requests a minute from one device.
        let timing = LocalWake.Timing()
        #expect(timing.repeats == .milliseconds(300) && timing.patience == .seconds(2) && timing.requests == 3)
        #expect(LocalWake.port == 47989)
    }

    /// One answer, kept from one datagram to the next on the port's queue.
    private final class Kept: @unchecked Sendable {
        private(set) var kept = Data()
        func keep(_ data: Data) { kept = data }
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
