import DaylightAccount
import DaylightIdentity
import Foundation
import Network

/// Opens direct connections to one paired Mac.
public struct DirectConnector: Sendable {
    private let hostID: UUID
    private let certificate: Data
    private let identity: DeviceIdentity
    private let signer: PeerSigner

    /// Connects to the Mac whose ID is `hostID` and whose certificate is
    /// `certificate`, both as pairing gave them, and presents `identity`,
    /// the identity this device paired with.
    public init(to hostID: UUID, certificate: Data, as identity: DeviceIdentity) throws(IdentityError) {
        self.hostID = hostID
        self.certificate = certificate
        self.identity = identity
        signer = try PeerSigner(identity: identity, peerCertificate: certificate, role: .client)
    }

    /// Connects to this paired Mac over the Internet, including cellular.
    /// Only the signed invitation and reply go through the account directory.
    /// The peers must reach each other directly. No relay or LAN fallback.
    /// Cancel the task to stop early and withdraw a pending invitation.
    public func connect(overInternetVia directory: DirectoryClient) async throws(DirectConnectionError) -> DirectLink {
        try await connect(overInternetVia: directory, observing: .cloudflare)
    }

    /// Only the cross-process tests substitute a loopback STUN server.
    /// Its scope rejects any non-loopback endpoint.
    func connect(overInternetVia directory: DirectoryClient,
                 observing server: STUNServer) async throws(DirectConnectionError) -> DirectLink {
        try await InternetConnection(host: hostID, signer: signer, directory: directory, server: server).connect()
    }

    /// Connects to the Mac at `address` on this device's own network, with no
    /// account. Asks the Mac to connect, for up to six seconds, then opens
    /// the link where the Mac says it listens, for up to six more. Cancel the
    /// task to give up sooner.
    ///
    /// The Mac's address proves nothing. The Mac signs its answer, and each
    /// end accepts only the other's pairing certificate.
    public func connect(onLocalNetworkAt address: IPv4Address) async throws(DirectConnectionError) -> DirectLink {
        try await connect(onLocalNetworkAt: address, port: LocalWake.port)
    }

    /// Asks at `port`, as only tests do anywhere but at ``LocalWake/port``.
    func connect(onLocalNetworkAt address: IPv4Address,
                 port: UInt16) async throws(DirectConnectionError) -> DirectLink {
        try await open(try await LocalWake.ask(hostID, at: address, port: port, as: signer))
    }

    /// How long one connection may take to open. On a local network one
    /// takes a few hundredths of a second.
    static let patience: Duration = .seconds(2)
    /// Between one connection that failed and the next.
    static let pause: Duration = .milliseconds(250)

    /// Opens the link that `offer` offers. The Mac waits through connections
    /// that fail, as anyone can start one, and drops the oldest unproven one
    /// if there are many. So a lost connection is tried again, until the
    /// offer runs out.
    func open(_ offer: LocalWake.Offer,
              patience: Duration = patience) async throws(DirectConnectionError) -> DirectLink {
        while true {
            let left = ContinuousClock.now.duration(to: offer.expires)
            guard left > .zero else { throw .linkFailed }
            do throws(LinkOpening.Failure) {
                return try await LinkOpening.open(to: offer.host, from: offer.local, as: identity,
                                                  expecting: certificate, timeout: min(patience, left))
            } catch {
                switch error {
                case .network, .timedOut: break
                case .untrusted, .notDaylight: throw .linkFailed
                case .cancelled: throw .cancelled
                case .identity: throw .failed
                }
            }
            do { try await Task.sleep(for: Self.pause) } catch { throw .cancelled }
        }
    }
}
