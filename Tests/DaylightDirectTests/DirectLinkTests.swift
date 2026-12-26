@testable import DaylightDirect
import DaylightIdentity
import Foundation
import Network
import Testing

/// The QUIC link, against a stand-in host on loopback.
struct DirectLinkTests {
    /// Longer than any test, so that it never runs out.
    private static let never = Duration.seconds(600)
    private static let local = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
    private let hostIdentity: DeviceIdentity
    private let device: DeviceIdentity

    init() throws {
        hostIdentity = try DeviceIdentity.generate(commonName: "Host")
        device = try DeviceIdentity.generate(commonName: "Device")
    }

    private func host(_ fault: SyntheticLinkHost.Fault? = nil) async throws -> SyntheticLinkHost {
        try await SyntheticLinkHost(hostIdentity, for: device.certificate, fault: fault)
    }

    private func open(_ host: SyntheticLinkHost, as identity: DeviceIdentity? = nil, expecting certificate: Data? = nil,
                      timeout: Duration = never) async throws(LinkOpening.Failure) -> DirectLink {
        try await LinkOpening.open(to: host.endpoint, from: Self.local, as: identity ?? device,
                                   expecting: certificate ?? hostIdentity.certificate, timeout: timeout)
    }

    /// A link and the stand-in host's end of it.
    private func pair(_ host: SyntheticLinkHost) async throws -> (link: DirectLink, peer: SyntheticLinkHost.Peer) {
        let link = try await open(host)
        var peers = host.peers.makeAsyncIterator()
        return (link, try #require(await peers.next()))
    }

    /// What a stream reads next, or nil at its end.
    private func read(_ stream: NWConnection, _ count: Int) async -> Data? {
        await withCheckedContinuation { continuation in
            stream.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private func datagram(_ link: DirectLink) async -> Data? {
        await withCheckedContinuation { continuation in link.receiveDatagram { continuation.resume(returning: $0) } }
    }

    // MARK: Opening

    #if DAYLIGHT_SESSION_DIAGNOSTICS && (targetEnvironment(simulator) || os(macOS))
    @Test func onlyExplicitIPv4LoopbackBenchmarksChangeTheQUICPacketLimit() {
        let enabled = ["DAYLIGHT_BENCHMARK": "1", "DAYLIGHT_BENCHMARK_MTU": "1500"]
        let peer = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 49001)
        let other = NWEndpoint.hostPort(host: .ipv4(.any), port: .any)
        let ipv6 = NWEndpoint.hostPort(host: .ipv6(.loopback), port: 49001)
        func check(_ environment: [String: String], from local: NWEndpoint, to host: NWEndpoint, limited: Bool) {
            let options = NWProtocolQUIC.Options(alpn: [LinkOpening.alpn])
            options.maxDatagramFrameSize = 1200
            let initial = options.maxUDPPayloadSize
            LinkOpening.applyBenchmarkMTU(to: options, from: local, peer: host, environment: environment)
            #expect(options.maxUDPPayloadSize == (limited ? 1472 : initial))
            #expect(options.maxDatagramFrameSize == 1200)
        }
        check(enabled, from: Self.local, to: peer, limited: true)
        check(["DAYLIGHT_BENCHMARK": "1"], from: Self.local, to: peer, limited: false)
        check(["DAYLIGHT_BENCHMARK_MTU": "1500"], from: Self.local, to: peer, limited: false)
        check(["DAYLIGHT_BENCHMARK": "1", "DAYLIGHT_BENCHMARK_MTU": "0"], from: Self.local, to: peer, limited: false)
        check(enabled, from: Self.local, to: other, limited: false)
        check(enabled, from: other, to: peer, limited: false)
        check(enabled, from: Self.local, to: ipv6, limited: false)
    }

    @Test(.timeLimit(.minutes(1))) func collectsControlTransfersWithCumulativeWriteCounters() async throws {
        let host = try await host()
        defer { host.stop() }
        let (link, peer) = try await pair(host)
        defer { link.close() }
        var writes = ControlWriteDiagnostics()
        _ = writes.attempt(.media(Data([1, 1, 1, 1, 2, 3, 4])), at: .now)
        let report = writes.attempt(.media(Data([1, 2] + Array(repeating: 0, count: 28))), at: .now)
        writes.complete(try #require(report), succeeded: true, at: .now)
        let counts = writes.summary(at: .now)
        let trace = link.queue.sync {
            ClientQUICDiagnostics(link.control, on: link.queue) { _ in counts }
        }
        link.control.send(content: Data([3, 4]), completion: .idempotent)
        #expect(await read(peer.control, 2) == Data([3, 4]))
        let deadline = ContinuousClock.now + .seconds(3)
        var samples = [ClientQUICSample]()
        while samples.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            samples = link.queue.sync { trace.history.summary(at: .now) }
        }
        let sample = try #require(samples.first)
        #expect(sample.fromAgeMs > sample.toAgeMs)
        #expect(sample.requestsAttempted == 1)
        #expect(sample.requestsProcessed == 0)
        #expect(sample.feedbackAttempted == 1)
        #expect(sample.feedbackProcessed == 1)
        _ = try JSONEncoder().encode(samples)
    }
    #endif

    @Test(.timeLimit(.minutes(1))) func opensOnceEachEndHasProvedItself() async throws {
        let host = try await host()
        defer { host.stop() }
        let (link, peer) = try await pair(host)
        #expect(host.certificates == [device.certificate])
        // The host refuses any control stream but its connection's second.
        #expect(host.streamNumbers.filter { $0 != 0 } == [4])
        // It could not have gone over the mobile network.
        #expect(link.control.parameters.prohibitedInterfaceTypes == [.cellular])
        // Nothing is left over on the control stream, either way.
        peer.send(Data([1, 2]))
        #expect(await read(link.control, 2) == Data([1, 2]))
        link.control.send(content: Data([3, 4]), completion: .idempotent)
        #expect(await read(peer.control, 2) == Data([3, 4]))
    }

    @Test(.timeLimit(.minutes(1))) func neverShowsItsCertificateToAnotherHost() async throws {
        let host = try await host()
        defer { host.stop() }
        let expected = try DeviceIdentity.generate(commonName: "Host")
        await #expect(throws: LinkOpening.Failure.untrusted) {
            try await open(host, expecting: expected.certificate)
        }
        #expect(host.certificates.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func failsWhereTheHostTakesAnotherDevice() async throws {
        let host = try await host()
        defer { host.stop() }
        let stranger = try DeviceIdentity.generate(commonName: "Device")
        await #expect(throws: LinkOpening.Failure.network) { try await open(host, as: stranger) }
        #expect(host.certificates == [stranger.certificate])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        SyntheticLinkHost.Fault.asksNoCertificate, .greets(Data("DLDH2".utf8)), .datagrams(1152),
    ]) func refusesAHostThatDoesNotBehaveAsOne(_ fault: SyntheticLinkHost.Fault) async throws {
        let host = try await host(fault)
        defer { host.stop() }
        await #expect(throws: LinkOpening.Failure.notDaylight) { try await open(host) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        SyntheticLinkHost.Fault.neverGreets, .protocolName("daylight-direct/2"), .datagrams(0),
    ]) func givesUpInTime(_ fault: SyntheticLinkHost.Fault) async throws {
        let host = try await host(fault)
        defer { host.stop() }
        await #expect(throws: LinkOpening.Failure.timedOut) { try await open(host, timeout: .milliseconds(300)) }
    }

    @Test(.timeLimit(.minutes(1))) func cancellingStopsOpening() async throws {
        let host = try await host(.neverGreets)
        defer { host.stop() }
        let opening = Task { () -> LinkOpening.Failure? in
            do throws(LinkOpening.Failure) { _ = try await open(host) } catch { return error }
            return nil
        }
        for await _ in host.hellos { break }
        opening.cancel()
        #expect(await opening.value == .cancelled)
        // One already cancelled contacts nobody.
        let late = Task { () -> LinkOpening.Failure? in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(LinkOpening.Failure) { _ = try await open(host) } catch { return error }
            return nil
        }
        #expect(await late.value == .cancelled)
        #expect(host.connections == 1)
    }

    // MARK: The open link

    @Test(.timeLimit(.minutes(1))) func passesOnDatagramsUnread() async throws {
        let host = try await host()
        defer { host.stop() }
        let (link, peer) = try await pair(host)
        // The longest a host sends, and the next one after it.
        for bytes in [Data(repeating: 7, count: 1152), Data([9])] {
            async let received = datagram(link)
            peer.datagrams.send(content: bytes, completion: .idempotent)
            #expect(await received == bytes)
        }
        async let last = datagram(link)
        link.close()
        #expect(await last == nil)
        #expect(await datagram(link) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func opensOneSpareStream() async throws {
        let host = try await host()
        defer { host.stop() }
        let (link, _) = try await pair(host)
        #expect(link.canOpenStream)
        let stream = try await link.openStream(on: DispatchQueue(label: "sharing"))
        #expect(!link.canOpenStream)
        // The host hears of a stream when something is written to it.
        stream.send(content: Data([5, 6]), completion: .idempotent)
        var streams = host.streams.makeAsyncIterator()
        let arrived = try #require(await streams.next())
        #expect(await read(arrived, 2) == Data([5, 6]))
        arrived.send(content: Data([7]), completion: .idempotent)
        #expect(await read(stream, 1) == Data([7]))
        await #expect(throws: LinkOpening.Failure.network) {
            try await link.openStream(on: DispatchQueue(label: "again"))
        }
        // It ends with the link.
        link.close()
        await promptly {
            #expect(await read(stream, 1) == nil)
            #expect(await read(arrived, 1) == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func opensNoStreamOnceClosedOrCancelled() async throws {
        let host = try await host()
        defer { host.stop() }
        let (link, _) = try await pair(host)
        let cancelled = Task { () -> LinkOpening.Failure? in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(LinkOpening.Failure) { _ = try await link.openStream(on: .main) } catch { return error }
            return nil
        }
        #expect(await cancelled.value == .cancelled)
        #expect(link.canOpenStream)
        // That took nothing from the link: it still opens one.
        _ = try await link.openStream(on: DispatchQueue(label: "sharing"))
        let (other, _) = try await pair(host)
        other.close()
        #expect(!other.canOpenStream)
        await #expect(throws: LinkOpening.Failure.network) {
            try await other.openStream(on: DispatchQueue(label: "sharing"))
        }
    }

    @Test(.timeLimit(.minutes(1))) func closesForTheHostWhenLetGo() async throws {
        let host = try await host()
        defer { host.stop() }
        var link: DirectLink? = try await open(host)
        var peers = host.peers.makeAsyncIterator()
        let peer = try #require(await peers.next())
        #expect(link?.control.state == .ready)
        link = nil
        await promptly { #expect(await read(peer.control, 1) == nil) }
    }

    @Test(.timeLimit(.minutes(1))) func endsWhenTheHostCloses() async throws {
        let host = try await host()
        defer { host.stop() }
        let (link, peer) = try await pair(host)
        peer.close()
        await promptly { #expect(await read(link.control, 1) == nil) }
    }

    // MARK: Connecting

    private static let hostID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!

    private func connector() throws -> DirectConnector {
        try DirectConnector(to: Self.hostID, certificate: hostIdentity.certificate, as: device)
    }

    /// An offer from `host` that runs out after `time`.
    private func offer(_ host: SyntheticLinkHost, for time: Duration = never) -> LocalWake.Offer {
        LocalWake.Offer(host: host.endpoint, local: Self.local, expires: .now + time)
    }

    @Test(.timeLimit(.minutes(1))) func asksThenConnectsWhereTheHostListens() async throws {
        let host = try await host()
        defer { host.stop() }
        let signer = try PeerSigner(identity: hostIdentity, peerCertificate: device.certificate, role: .host)
        let asked = try SyntheticWakePort { [port = host.port] in [try! signer.answer($0, port: port)] }
        let link = try await connector().connect(onLocalNetworkAt: .loopback, port: asked.port)
        #expect(link.control.state == .ready)
        // It asked for this host, and again if a busy machine was slow to
        // answer. How often it asks is LocalWakeTests' to check.
        let request = try WakeRequest(wire: #require(asked.received.first).wire)
        try request.verify(host: Self.hostID, now: Date(), verifier: signer.verifier)
    }

    @Test(.timeLimit(.minutes(1))) func triesAgainWhenTheHostDropsAConnection() async throws {
        let host = try await host(.closes(2))
        defer { host.stop() }
        let link = try await connector().open(offer(host))
        #expect(link.control.state == .ready)
        #expect(host.connections == 3)
    }

    @Test(.timeLimit(.minutes(1))) func triesAgainWhenAConnectionStalls() async throws {
        // One that never says it failed, as when its last packets are lost.
        let host = try await host(.neverGreets)
        defer { host.stop() }
        let opening = Task { [connector = try connector(), offer = offer(host)] () -> DirectConnectionError? in
            do throws(DirectConnectionError) {
                _ = try await connector.open(offer, patience: .milliseconds(300))
            } catch { return error }
            return nil
        }
        var hellos = host.hellos.makeAsyncIterator()
        for _ in 0..<2 { await hellos.next() }
        opening.cancel()
        #expect(await opening.value == .cancelled)
    }

    @Test(.timeLimit(.minutes(1))) func stopsTryingOnceTheOfferRunsOut() async throws {
        let host = try await host(.closes(.max))
        defer { host.stop() }
        await #expect(throws: DirectConnectionError.linkFailed) {
            try await connector().open(offer(host, for: .seconds(1)))
        }
        #expect(host.connections >= 1)
        let late = try await self.host()
        defer { late.stop() }
        await #expect(throws: DirectConnectionError.linkFailed) {
            try await connector().open(offer(late, for: .zero))
        }
        #expect(late.connections == 0)
    }

    @Test(.timeLimit(.minutes(1))) func neverTriesAnotherHostAgain() async throws {
        let impostor = try await SyntheticLinkHost(.generate(), for: device.certificate)
        defer { impostor.stop() }
        await #expect(throws: DirectConnectionError.linkFailed) { try await connector().open(offer(impostor)) }
        #expect(impostor.connections == 1 && impostor.certificates.isEmpty)
    }

    @Test func needsAnotherMacsCertificate() throws {
        #expect(throws: IdentityError.samePeer) {
            try DirectConnector(to: Self.hostID, certificate: device.certificate, as: device)
        }
        #expect(throws: IdentityError.certificate) {
            try DirectConnector(to: Self.hostID, certificate: Data([1]), as: device)
        }
    }
}
