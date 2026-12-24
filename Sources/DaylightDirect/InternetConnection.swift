import DaylightAccount
import DaylightIdentity
import Foundation
import Network

/// The only coordinator operations a connection attempt needs.
protocol InvitationDirectory: Sendable {
    func requestConnection(to host: UUID, payload: Data) async throws -> ConnectionRequestReceipt
    func connectionAnswer(to id: UUID, from host: UUID) async throws -> Data?
    func cancelConnectionRequest(_ id: UUID, to host: UUID) async throws
}

extension DirectoryClient: InvitationDirectory {}

struct InternetConnection: Sendable {
    let host: UUID
    let signer: PeerSigner
    let directory: any InvitationDirectory
    var server: STUNServer = .cloudflare
    var timeout: Duration = .seconds(25)
    // On iOS the system can substitute a new QUIC source port even with
    // requiredLocalEndpoint set. Keep the mapped socket for the whole link.
    #if os(iOS)
    var keepSocket = true
    #else
    var keepSocket = false
    #endif

    /// One deadline covers DNS, STUN, HTTPS, peer probes and QUIC.
    func connect() async throws(DirectConnectionError) -> DirectLink {
        do {
            let link = try await withThrowingTaskGroup(of: DirectLink.self) { group in
                group.addTask { try await open() }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw DirectConnectionError.noAnswer
                }
                defer { group.cancelAll() }
                guard let first = try await group.next() else { throw CancellationError() }
                return first
            }
            guard !Task.isCancelled else {
                link.close()
                throw CancellationError()
            }
            return link
        } catch {
            if Task.isCancelled || error is CancellationError { throw .cancelled }
            if let failure = error as? DirectConnectionError { throw failure }
            if error as? AccountError == .httpStatus(404) { throw .noAnswer }
            if error is IdentityError { throw .failed }
            throw .unreachable
        }
    }

    private func open() async throws -> DirectLink {
        try Task.checkCancellation()
        let observer = try await server.resolve()
        try Task.checkCancellation()
        let identity = try DeviceIdentity.generate()
        let socket = try RendezvousPort(scope: observer.scope)
        defer { socket.close() }
        let mapped = try await socket.observe(at: observer)
        let invitation = try InternetInvitation(to: host, from: mapped, certificate: identity.certificate,
                                                signer: signer)
        try Task.checkCancellation()
        let receipt = try await directory.requestConnection(to: host, payload: invitation.wire)
        do {
            let reply = try await answer(to: receipt)
            try Task.checkCancellation()
            guard let acceptance = try? invitation.accept(reply) else { throw DirectConnectionError.linkFailed }
            try await socket.punch(acceptance)
            let path = keepSocket ? try MappedQUICPath(socket, peer: acceptance.peer) : nil
            socket.close()
            // Let the host replace its own UDP socket with the QUIC listener.
            try await Task.sleep(for: .milliseconds(100))
            let link = try await authenticate(acceptance, from: socket.local, as: identity, path: path)
            if let path { link.retainPath(path) }
            try Task.checkCancellation()
            return link
        } catch {
            // Withdrawal must survive caller cancellation. DirectoryClient
            // itself withdraws any receipt that arrived too late to return.
            Task { [directory, host] in try? await directory.cancelConnectionRequest(receipt.id, to: host) }
            throw error
        }
    }

    private func answer(to receipt: ConnectionRequestReceipt) async throws -> Data {
        let expiry = ContinuousClock.now + receipt.expiresIn
        while ContinuousClock.now < expiry {
            try Task.checkCancellation()
            if let answer = try await directory.connectionAnswer(to: receipt.id, from: host) {
                guard ContinuousClock.now < expiry else { break }
                return answer
            }
            // A proxy or a busy server might return 204 immediately.
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DirectConnectionError.noAnswer
    }

    private func authenticate(_ acceptance: InternetInvitation.Acceptance, from local: NWEndpoint,
                              as identity: DeviceIdentity, path: MappedQUICPath?) async throws(DirectConnectionError) -> DirectLink {
        do {
            let source: NWEndpoint = path == nil ? local : .hostPort(host: .ipv4(.loopback), port: .any)
            return try await LinkOpening.open(to: path?.endpoint ?? acceptance.peer.endpoint, from: source, as: identity,
                                              pin: .internetSHA256(acceptance.fingerprint), timeout: .seconds(6))
        } catch {
            switch error {
            case .identity: throw .failed
            case .cancelled: throw .cancelled
            case .network, .timedOut, .notDaylight, .untrusted: throw .linkFailed
            }
        }
    }
}
