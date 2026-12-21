import DaylightIdentity
import Foundation
import Network
import Security

/// Pairs this device with a Daylight host on the same network, using the
/// host's GameStream pairing routes.
///
/// The app shows a ``PairingPIN`` and its device's
/// `DeviceIdentity/nameOnMac`, then calls ``pair(host:port:pin:)``. The
/// Mac asks its owner to pair with that device. Its owner enters the PIN
/// and chooses Pair & Allow or Pair Only, or chooses Decline. Both ends
/// then prove they used the same PIN, and this device pins the Mac's
/// certificate over the Mac's TLS listener. Over that pinned connection it
/// reads the Mac's ID and name.
///
/// After the first reply every request goes to the IPv4 address that sent
/// it. IPv4 is the only family a host listens on.
public struct PairingClient: Sendable {
    /// The port a Daylight host takes pairing requests on.
    public static let port: UInt16 = 47989
    /// How long the Mac's owner has to answer a pairing request: the Mac
    /// withdraws a request after 90 seconds, so this device stops waiting
    /// then too. Count down from it while the request waits.
    public static let approvalWindow: Duration = .seconds(90)

    private let identity: DeviceIdentity
    private let approvalWindow: Duration
    private let requestTimeout: Duration

    /// A client that pairs as `identity`, the identity this device keeps.
    public init(identity: DeviceIdentity) {
        self.init(identity: identity, approvalWindow: Self.approvalWindow, requestTimeout: .seconds(10))
    }

    init(identity: DeviceIdentity, approvalWindow: Duration, requestTimeout: Duration) {
        self.identity = identity
        self.approvalWindow = approvalWindow
        self.requestTimeout = requestTimeout
    }

    /// Pairs with a host that Bonjour found, while this device shows `pin`.
    /// See ``pair(host:port:pin:)``.
    public func pair(with host: DiscoveredHost, pin: PairingPIN) async throws(PairingError) -> PairedHost {
        try await pair(host: host.host, port: host.port, pin: pin)
    }

    /// Pairs with the host at `host`, a host name or IPv4 address, while
    /// this device shows `pin`. Returns once the Mac has saved the pairing
    /// and, over the pinned connection, has said that it trusts this
    /// device, given the same ID as at first, and named the host version
    /// this kit speaks.
    ///
    /// If the exchange fails after the request reached the Mac, the client
    /// withdraws it with `/unpair` before throwing, so the Mac's owner is
    /// not left with a stale request and a new attempt can start at once.
    /// Cancelling the task withdraws the request the same way and throws
    /// ``PairingError/cancelled``.
    ///
    /// Only that last check comes after the Mac saves the pairing. If it
    /// fails, with ``PairingError/unreachable`` or
    /// ``PairingError/unverified``, the Mac keeps the pairing, because
    /// withdrawing only cancels a pending request, while this device
    /// stores nothing.
    public func pair(host: String, port: UInt16 = Self.port, pin: PairingPIN) async throws(PairingError) -> PairedHost {
        guard !host.isEmpty, let target = NWEndpoint.Port(rawValue: port), port != 0 else { throw .noHost }
        let own: PairingCertificate
        do throws(PairingError) { own = try PairingCertificate(der: identity.certificate) } catch { throw .failed }

        let info: ServerInfo
        let first: HTTPExchange.Reply
        do throws(ExchangeError) {
            first = try await HTTPExchange.send(HTTPRequest.get("/serverinfo", [], host: host, port: port),
                                                to: .hostPort(host: NWEndpoint.Host(host), port: target),
                                                timeout: requestTimeout, limit: ServerInfo.limit)
            guard first.response.status == 200 else { throw .invalidReply }
            info = try ServerInfo(HostReply(first.response.body))
        } catch {
            throw error.beforeHost
        }

        let run = Run(address: Address(reached: first.remote, fallback: host), port: port,
                      id: Hex.encode(try PairingCrypto.random(8)), requestTimeout: requestTimeout)
        do throws(PairingError) {
            let (certificate, confirmed) = try await run.exchange(identity: identity, own: own, pin: pin, info: info,
                                                                  approvalWindow: approvalWindow)
            return PairedHost(certificate: certificate,
                              pairID: PairID.derive(hostCertificate: certificate,
                                                    clientCertificate: identity.certificate),
                              hostID: confirmed.id, name: DiscoveredHost.displayName(confirmed.name) ?? host,
                              address: HostAddress(host: host, port: port, lastIPv4: run.address.ipv4))
        } catch {
            await run.withdraw()
            throw error
        }
    }
}

extension ExchangeError {
    /// What a failed first request means: nothing at the address speaks
    /// the pairing protocol.
    var beforeHost: PairingError {
        switch self {
        case .connection, .timedOut, .invalidReply, .pinRejected: .noHost
        case .localNetworkDenied: .localNetworkDenied
        case .cancelled: .cancelled
        case .setup: .failed
        }
    }

    /// What a failed step means once the host has answered. A step that
    /// runs out of time fails with `timedOut`.
    func duringExchange(timedOut: PairingError) -> PairingError {
        switch self {
        case .connection: .unreachable
        case .timedOut: timedOut
        case .localNetworkDenied: .localNetworkDenied
        case .pinRejected, .invalidReply: .unverified
        case .cancelled: .cancelled
        case .setup: .failed
        }
    }
}

/// Where the first reply came from. Later requests go there, so a name
/// that resolves to several machines cannot switch hosts mid-exchange.
private struct Address: Sendable {
    let host: NWEndpoint.Host
    /// The Host header's host part.
    let header: String
    /// The IPv4 address that answered, in dotted decimal, if one did.
    let ipv4: String?

    init(reached: NWEndpoint?, fallback: String) {
        if case .hostPort(let host, _)? = reached, case .ipv4(let address) = host {
            self.host = .ipv4(address)
            header = HostAddress.dotted(address.rawValue)
            ipv4 = header
        } else {
            host = NWEndpoint.Host(fallback)
            header = fallback
            ipv4 = nil
        }
    }

    func endpoint(_ port: UInt16) -> NWEndpoint {
        .hostPort(host: host, port: NWEndpoint.Port(rawValue: port) ?? .any)
    }
}

/// One attempt: a fresh pairing ID, and the steps in order.
private struct Run: Sendable {
    let address: Address
    let port: UInt16
    /// Identifies this attempt to the host. A new one each time, so
    /// withdrawing a failed attempt can never touch the next.
    let id: String
    let requestTimeout: Duration

    /// Runs the exchange. Returns the Mac's certificate, and what the Mac
    /// says over the pinned connection once it has saved the pairing.
    func exchange(identity: DeviceIdentity, own: PairingCertificate, pin: PairingPIN, info: ServerInfo,
                  approvalWindow: Duration) async throws(PairingError) -> (Data, PairedServerInfo) {
        let salt = try PairingCrypto.random(16)
        let crypto = PairingCrypto(salt: salt, pin: pin)

        // 1. The host holds this until its owner answers, and replies with
        // its certificate if they pair.
        let pem = PairingCertificate.pem(identity.certificate)
        let offer = try await step([("phrase", "getservercert"), ("salt", Hex.encode(salt)),
                                    ("clientcert", Hex.encode(pem))],
                                   timeout: approvalWindow, timedOut: .expired)
        guard let plain = offer.field("plaincert").flatMap(Hex.decode) else { throw .unverified }
        let host = try PairingCertificate(pem: plain)

        // 2. Challenge the host, which answers with a hash over its own
        // certificate and a challenge for this device.
        let challenge = try PairingCrypto.random(16)
        let answer = try await step([("clientchallenge", Hex.encode(try crypto.clientChallenge(challenge)))])
        guard let response = answer.field("challengeresponse").flatMap(Hex.decode) else { throw .unverified }
        let (hostHash, hostChallenge) = try crypto.challengeResponse(response)

        // 3. Answer the host's challenge. The host reveals its secret,
        // signed with its certificate's key. Only then can this device
        // check the hash from step 2, which proves the host used the PIN.
        let secret = try PairingCrypto.random(16)
        let reveal = try await step([("serverchallengeresp", Hex.encode(
            try crypto.serverChallengeResponse(challenge: hostChallenge, certificateSignature: own.signature,
                                               secret: secret)))])
        guard let revealed = reveal.field("pairingsecret").flatMap(Hex.decode),
              revealed.count == 16 + SecKeyGetBlockSize(host.key) else { throw .unverified }
        let hostSecret = revealed.prefix(16)
        guard host.verifies(revealed.dropFirst(16), of: hostSecret) else { throw .unverified }
        guard PairingCrypto.hostKnowsPIN(hash: hostHash, challenge: challenge,
                                         certificateSignature: host.signature, secret: hostSecret) else {
            throw .wrongPIN
        }

        // 4. Reveal this device's secret, signed, which proves the same.
        let signature: Data
        do throws(IdentityError) { signature = try identity.pairingSignature(secret: secret) } catch { throw .failed }
        _ = try await step([("clientpairingsecret", Hex.encode(secret + signature))])

        // 5. Over TLS, each end presents the certificate it sent. The host
        // saves the pairing, and this device accepts only the host's
        // certificate.
        let tls: SecIdentity
        do throws(IdentityError) { tls = try identity.tlsIdentity() } catch { throw .failed }
        let pinned = PinnedTLS(identity: tls, server: host.der)
        _ = try await step([("phrase", "pairchallenge")], port: info.httpsPort, tls: pinned)

        // 6. Over TLS pinned the same way, read what the Mac tells a device
        // it trusts. The anonymous `/serverinfo` is not authenticated, so
        // the Mac's ID and name come from here.
        let confirmed: PairedServerInfo
        do throws(ExchangeError) {
            confirmed = try await PairedServerInfo.read(from: address.host, header: address.header,
                                                        port: info.httpsPort, tls: pinned, timeout: requestTimeout)
        } catch {
            throw error.duringExchange(timedOut: .unreachable)
        }
        guard confirmed.id == info.id else { throw .unverified }
        return (host.der, confirmed)
    }

    /// Asks the host to drop this attempt. Runs even when the caller was
    /// cancelled, and gives up quickly: the host's own deadlines end the
    /// attempt anyway.
    func withdraw() async {
        let request = HTTPRequest.get("/unpair", [("uniqueid", id)], host: address.header, port: port)
        let endpoint = address.endpoint(port)
        await Task {
            _ = try? await HTTPExchange.send(request, to: endpoint, timeout: .seconds(2))
        }.value
    }

    private func step(_ fields: [(String, String)], port: UInt16? = nil, tls: PinnedTLS? = nil,
                      timeout: Duration? = nil,
                      timedOut: PairingError = .unreachable) async throws(PairingError) -> HostReply {
        if Task.isCancelled { throw .cancelled }
        let port = port ?? self.port
        let request = HTTPRequest.get("/pair", [("uniqueid", id)] + fields, host: address.header, port: port)
        let reply: HostReply
        do throws(ExchangeError) {
            let exchange = try await HTTPExchange.send(request, to: address.endpoint(port), tls: tls,
                                                       timeout: timeout ?? requestTimeout)
            guard exchange.response.status == 200 else { throw .invalidReply }
            reply = try HostReply(exchange.response.body)
        } catch {
            throw error.duringExchange(timedOut: timedOut)
        }
        return try reply.accepted()
    }
}
