import CryptoKit
@testable import DaylightAccount
@testable import DaylightDirect
import DaylightIdentity
import Foundation
import Network
import Testing

/// Directory and host doubles. There are no network operations off this
/// machine. Only an invitation and an acceptance cross the directory API.
private actor TestDirectory: InvitationDirectory {
    enum Mode { case answer, invalidSignature, silence, expire }
    let host = UUID()
    let requestID = UUID()
    let signer: PeerSigner
    let mode: Mode
    let fingerprint: Data
    let probePort: UInt16
    private(set) var invitation: Data?
    private(set) var probes: Data?
    private(set) var withdrawn = 0
    private(set) var polls = 0

    init(pairing: DeviceIdentity, device: DeviceIdentity, session: DeviceIdentity,
         probePort: UInt16, mode: Mode) throws {
        self.probePort = probePort
        self.mode = mode
        signer = try PeerSigner(identity: pairing, peerCertificate: device.certificate, role: .host)
        fingerprint = Data(SHA256.hash(data: session.certificate))
    }

    func requestConnection(to target: UUID, payload: Data) async throws -> ConnectionRequestReceipt {
        #expect(target == host)
        #expect(invitation == nil)
        #expect(payload.count == 356)
        #expect(payload.prefix(36) == Data("DLI1".utf8) + signer.pairID)
        #expect(payload[36..<52] == withUnsafeBytes(of: host.uuid) { Data($0) })
        try signer.verify(payload[36..<100], signature: payload.suffix(256), for: .invitation)
        invitation = payload
        return ConnectionRequestReceipt(id: requestID, expiresIn: mode == .expire ? .zero : .seconds(30))
    }

    func connectionAnswer(to id: UUID, from target: UUID) async throws -> Data? {
        #expect(id == requestID && target == host)
        polls += 1
        if mode == .silence { try await Task.sleep(for: .seconds(60)) }
        guard polls > 1 else { return nil }
        let body = try #require(invitation?[36..<100])
        let endpoint = Data([127, 0, 0, 1, UInt8(probePort >> 8), UInt8(probePort & 255), 0, 0])
        let response = Data(SHA256.hash(data: body).prefix(24)) + endpoint + fingerprint
        probes = Data("DLP2".utf8) + Data([2]) + Data(SHA256.hash(data: body + response))
        var wire = Data("DLC1".utf8) + response + (try signer.sign(response, for: .acceptance))
        if mode == .invalidSignature { wire[68] ^= 1 }
        return wire
    }

    func cancelConnectionRequest(_ id: UUID, to target: UUID) async throws {
        #expect(target == host && id == requestID)
        withdrawn += 1
    }
}

struct InternetConnectionTests {
    private let mac: DeviceIdentity
    private let device: DeviceIdentity
    private let session: DeviceIdentity
    private let stun: SyntheticWakePort
    private let probe: SyntheticWakePort
    private let signer: PeerSigner

    init() throws {
        mac = try DeviceIdentity.generate()
        device = try DeviceIdentity.generate()
        session = try DeviceIdentity.generate()
        signer = try PeerSigner(identity: device, peerCertificate: mac.certificate, role: .client)
        stun = try SyntheticWakePort { packet in
            guard packet.wire.count == 20 else { return [] }
            let port = packet.source ^ 0x2112
            let attr = Data([0, 32, 0, 8, 0, 1, UInt8(port >> 8), UInt8(port & 255), 0x5e, 0x12, 0xa4, 0x43])
            return [Data([1, 1, 0, 12]) + packet.wire.suffix(16) + attr]
        }
        probe = try SyntheticWakePort { packet in
            guard packet.wire.count == 37 else { return [] }
            // Reflect the first probe. Only a second, directional response
            // should let the client proceed.
            if packet.copy == 1 { return [packet.wire] }
            var response = packet.wire
            response[4] = 1
            return [response]
        }
    }

    private func attempt(_ mode: TestDirectory.Mode, timeout: Duration = .seconds(12)) throws
        -> (TestDirectory, InternetConnection) {
        let directory = try TestDirectory(pairing: mac, device: device, session: session,
                                          probePort: probe.port, mode: mode)
        let connection = InternetConnection(host: directory.host, signer: signer, directory: directory,
                                            server: .loopback(stun.port), timeout: timeout)
        return (directory, connection)
    }

    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // macOS can test both strategies. On iOS the native handoff can
    // silently change the source port, so it always keeps the socket.
    #if os(iOS)
    private static let socketModes = [true]
    #else
    private static let socketModes = [true, false]
    #endif

    @Test(.timeLimit(.minutes(1)), arguments: [true, false], socketModes)
    func pinsBothOneUseIdentitiesAndReusesThePunchedPorts(correctPin: Bool, keepSocket: Bool) async throws {
        let (directory, original) = try attempt(.answer)
        var connection = original
        connection.keepSocket = keepSocket
        let task = Task { [connection] in try await connection.connect() }
        defer { task.cancel() }
        try await until { probe.received.count >= 2 }
        await probe.stop()
        let request = try #require(await directory.invitation)
        let expectedProbe = try #require(await directory.probes)
        let observed = try #require(stun.received.first)
        #expect(probe.received.allSatisfy { $0.source == observed.source && $0.wire == expectedProbe })
        #expect(request[60..<64] == Data([127, 0, 0, 1]))
        #expect(request[64..<66] == withUnsafeBytes(of: observed.source.bigEndian) { Data($0) })
        let port = try #require(NWEndpoint.Port(rawValue: probe.port))
        let host = try await SyntheticLinkHost(correctPin ? session : mac, for: request[68..<100],
                                               listeningOn: port, checkFingerprint: true)
        defer { host.stop() }
        if correctPin {
            let link = try await task.value
            defer { link.close() }
            #expect(await directory.withdrawn == 0)
            #expect(await directory.polls == 2)
            #expect(host.certificates.count == 1)
            #expect(host.certificates.first != device.certificate)
            #expect(link.control.parameters.prohibitedInterfaceTypes?.contains(.cellular) != true)
            guard case .hostPort(_, let local)? = link.control.currentPath?.localEndpoint else {
                Issue.record("The open control connection has no local port")
                return
            }
            var peers = host.peers.makeAsyncIterator()
            let peer = try #require(await peers.next())
            guard case .hostPort(_, let remote)? = peer.control.currentPath?.remoteEndpoint else {
                Issue.record("The host did not see a QUIC peer")
                return
            }
            // Only the port seen by the Mac can traverse the two routers.
            #expect(remote.rawValue == observed.source)
            if keepSocket {
                #expect(local.rawValue != observed.source)
            } else {
                #expect(local.rawValue == observed.source)
            }
        } else {
            await #expect(throws: DirectConnectionError.linkFailed) { try await task.value }
            #expect(host.certificates.isEmpty)
            try await until { await directory.withdrawn == 1 }
        }
    }

    @Test func rejectsTamperingBeforeSendingAnyPeerTraffic() async throws {
        let (directory, connection) = try attempt(.invalidSignature)
        await #expect(throws: DirectConnectionError.linkFailed) { try await connection.connect() }
        try await until { await directory.withdrawn == 1 }
        #expect(probe.received.isEmpty)
    }

    @Test func neverUsesAnExpiredReceipt() async throws {
        let (directory, connection) = try attempt(.expire)
        await #expect(throws: DirectConnectionError.noAnswer) { try await connection.connect() }
        try await until { await directory.withdrawn == 1 }
        #expect(await directory.polls == 0)
        #expect(probe.received.isEmpty)
    }

    @Test func cancellationDuringPollingWithdrawsAndStops() async throws {
        let (directory, connection) = try attempt(.silence)
        let task = Task { try await connection.connect() }
        try await until { await directory.polls == 1 }
        task.cancel()
        await #expect(throws: DirectConnectionError.cancelled) { try await task.value }
        try await until { await directory.withdrawn == 1 }
        #expect(probe.received.isEmpty)
    }

    @Test func overallDeadlineInterruptsTheDirectoryWait() async throws {
        let (directory, connection) = try attempt(.silence, timeout: .seconds(2))
        await #expect(throws: DirectConnectionError.noAnswer) { try await connection.connect() }
        try await until { await directory.withdrawn == 1 }
        #expect(probe.received.isEmpty)
    }
}
