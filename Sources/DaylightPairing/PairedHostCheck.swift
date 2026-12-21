import DaylightIdentity
import Foundation
import Network
import Security

/// Why a check found no paired Mac, or no host at all.
///
/// A later version may add a case, for a Mac that proves itself but no
/// longer trusts this device.
public enum HostCheckError: Error, Equatable, Sendable {
    /// For `find`, nothing at the address proved that it is a paired Mac.
    /// Nothing may answer there, another device may, or the Mac may no
    /// longer trust this device. For `check`, nothing answered there as a
    /// host. Neither goes on at an address that does not lead straight to
    /// the host: an IPv6 address, a name that leads to this device, or an
    /// address a router forwards to the host.
    case notFound
    /// Local Network access is off for this app.
    case localNetworkDenied
    /// The task was cancelled.
    case cancelled
    /// This device could not make its TLS identity.
    case failed
}

/// Finds the Macs this device has paired with on the local network, and
/// accepts a Mac only once it proves that it is that Mac. Nothing is
/// accepted on an address alone.
///
/// At an address it reads the anonymous `/serverinfo` once, for the host's
/// ID, name, TLS port and address. It goes on only where the address leads
/// straight to the host, as pairing requires: the address as given must be
/// the IPv4 address that answered, or a host name that does not lead to
/// this device, and the host must say that it serves on the IPv4 address
/// that answered. An IPv6 address is refused before anything is sent.
/// Nothing authenticates that reply, so its ID only chooses which
/// certificate to expect, and the address only stops early where no Mac
/// could pass.
/// If the ID is a paired Mac's, then, over TLS to the IPv4 address that
/// answered, it presents this device's identity and accepts only that
/// Mac's certificate. A host with another certificate never receives this
/// device's. Over that connection the Mac must say that it trusts this
/// device, and give the same ID, the same TLS port, and the address that
/// answered as the one it serves on.
///
/// A call that finds a paired Mac returns its pairing with the name and
/// address the Mac now has. Save it in place of the one passed in.
public struct PairedHostCheck: Sendable {
    /// How long each request may take unless the caller says otherwise. A
    /// Mac on the local network answers at once, so it is short.
    public static let requestTimeout: Duration = .seconds(3)

    private let identity: DeviceIdentity
    private let requestTimeout: Duration
    /// Which addresses as given the check goes on from. Only tests choose a
    /// rule other than ``AnsweringHost/isDirect``, which no name passes on
    /// loopback.
    private let accepts: @Sendable (AnsweringHost) -> Bool

    /// A check that presents `identity`, the identity this device pairs
    /// with. Each request fails once `requestTimeout` has passed.
    public init(identity: DeviceIdentity, requestTimeout: Duration = Self.requestTimeout) {
        self.init(identity: identity, requestTimeout: requestTimeout, accepting: { $0.isDirect })
    }

    init(identity: DeviceIdentity, requestTimeout: Duration,
         accepting accepts: @escaping @Sendable (AnsweringHost) -> Bool) {
        self.identity = identity
        self.requestTimeout = requestTimeout
        self.accepts = accepts
    }

    /// Looks for the Mac of `host` where this device last reached it: at
    /// its address's ``HostAddress/host`` first, then, if the Mac was not
    /// found there, at its ``HostAddress/lastIPv4`` unless that is the same
    /// text. Returns the pairing with the name the Mac now gives, and with
    /// the IPv4 address that answered. The address as given stays.
    public func find(_ host: PairedHost) async throws(HostCheckError) -> PairedHost {
        let address = host.address
        let certificates = [host.hostID: host.certificate]
        let info: PairedServerInfo
        do throws(HostCheckError) {
            info = try await confirm(among: certificates, host: address.host, port: address.port)
        } catch .notFound {
            guard let last = address.lastIPv4, last != address.host else { throw .notFound }
            info = try await confirm(among: certificates, host: last, port: address.port)
        }
        return host.found(info, at: address.host, port: address.port)
    }

    /// Looks at a host that Bonjour found for any of the Macs in `hosts`.
    /// See ``find(among:host:port:)``.
    public func find(among hosts: [PairedHost], at discovered: DiscoveredHost) async throws(HostCheckError) -> PairedHost {
        try await find(among: hosts, host: discovered.host, port: discovered.port)
    }

    /// Looks at `host`, a host name or IPv4 address, on the pairing port
    /// `port`, for the Mac in `hosts` whose ID answers there. Returns that
    /// Mac's pairing with the name the Mac now gives, and with `host`,
    /// `port` and the IPv4 address that answered as its address.
    ///
    /// Contacts nothing if `hosts` is empty. If `hosts` holds more than one
    /// pairing with the same Mac, the last is used.
    public func find(among hosts: [PairedHost], host: String,
                     port: UInt16 = PairingClient.port) async throws(HostCheckError) -> PairedHost {
        guard !hosts.isEmpty else { throw .notFound }
        guard case .paired(let paired) = try await check(among: hosts, host: host, port: port) else {
            throw .notFound
        }
        return paired
    }

    /// Looks at a host that Bonjour found, for any of the Macs in `hosts`,
    /// and says what answers there. See ``check(among:host:port:)``.
    public func check(among hosts: [PairedHost],
                      at discovered: DiscoveredHost) async throws(HostCheckError) -> CheckedHost {
        try await check(among: hosts, host: discovered.host, port: discovered.port)
    }

    /// Looks at `host`, a host name or IPv4 address, on the pairing port
    /// `port`, and says what answers there: the Mac in `hosts` whose ID
    /// answers, once it proves it, as ``find(among:host:port:)`` returns
    /// it; or what any other host claims to be. That includes a host that
    /// gives a paired Mac's ID without proving it: a Mac that no longer
    /// trusts this device, or a host whose certificate is not that Mac's,
    /// which never receives this device's certificate.
    ///
    /// Throws ``HostCheckError/notFound`` where nothing answers as a host,
    /// or where the address doesn't lead straight to the host. Unlike
    /// `find`, it reads the anonymous `/serverinfo` even when `hosts` is
    /// empty. If `hosts` holds more than one pairing with the same Mac, the
    /// last is used.
    public func check(among hosts: [PairedHost], host: String,
                      port: UInt16 = PairingClient.port) async throws(HostCheckError) -> CheckedHost {
        let byID = Dictionary(hosts.map { ($0.hostID, $0) }) { _, last in last }
        let answer = try await look(among: byID.mapValues(\.certificate), host: host, port: port)
        guard let proof = answer.proof, let paired = byID[proof.id] else {
            let name = DiscoveredHost.displayName(answer.claim.name) ?? host
            return .unpaired(HostClaim(id: answer.claim.id, name: name))
        }
        return .paired(paired.found(proof, at: host, port: port))
    }

    /// Looks at `host`, a host name or IPv4 address, on the pairing port
    /// `port`, for the paired Mac whose ID answers there. `certificates`
    /// holds each paired Mac's certificate by its ID. Returns what the Mac
    /// says over the pinned connection, or throws
    /// ``HostCheckError/notFound`` if no paired Mac proved itself there.
    func confirm(among certificates: [UUID: Data], host: String,
                 port: UInt16) async throws(HostCheckError) -> PairedServerInfo {
        guard let proof = try await look(among: certificates, host: host, port: port).proof else { throw .notFound }
        return proof
    }

    /// Reads what the host at `host` and `port` says about itself and, if
    /// its ID is in `certificates`, has it prove that it is that Mac over a
    /// connection pinned to that certificate. Returns the anonymous reply,
    /// with what the Mac said over the pinned connection if it proved it.
    /// Throws ``HostCheckError/notFound`` where nothing answers as a host,
    /// or where the address doesn't lead straight to the host.
    func look(among certificates: [UUID: Data], host: String,
              port: UInt16) async throws(HostCheckError) -> (claim: ServerInfo, proof: PairedServerInfo?) {
        guard AnsweringHost.canAnswer(at: host), let target = NWEndpoint.Port(rawValue: port), port != 0 else {
            throw .notFound
        }
        let first: HTTPExchange.Reply
        do throws(ExchangeError) {
            first = try await HTTPExchange.send(HTTPRequest.get("/serverinfo", [], host: host, port: port),
                                                to: .hostPort(host: NWEndpoint.Host(host), port: target),
                                                timeout: requestTimeout, limit: ServerInfo.limit)
        } catch {
            throw error.whileFinding
        }
        guard first.response.status == 200, let info = try? ServerInfo(HostReply(first.response.body)),
              let address = AnsweringHost(given: host, remote: first.remote),
              accepts(address), info.localAddress == address.ipv4
        else { throw .notFound }
        guard let certificate = certificates[info.id] else { return (info, nil) }

        let tls: SecIdentity
        do throws(IdentityError) { tls = try identity.tlsIdentity() } catch { throw .failed }
        let paired: PairedServerInfo
        do throws(ExchangeError) {
            paired = try await PairedServerInfo.read(at: address, port: info.httpsPort,
                                                     tls: PinnedTLS(identity: tls, server: certificate),
                                                     timeout: requestTimeout)
        } catch {
            // A host that doesn't prove it, as an impostor or a Mac that no
            // longer trusts this device can't, has only claimed the ID.
            guard case .notFound = error.whileFinding else { throw error.whileFinding }
            return (info, nil)
        }
        guard paired.id == info.id, paired.httpsPort == info.httpsPort, paired.localAddress == address.ipv4 else {
            return (info, nil)
        }
        return (info, paired)
    }
}

extension PairedHost {
    /// This pairing as the Mac said over the pinned connection when it
    /// answered at `host` and `port`: with its name, unless it gave none,
    /// and with that address.
    func found(_ info: PairedServerInfo, at host: String, port: UInt16) -> PairedHost {
        PairedHost(certificate: certificate, pairID: pairID, hostID: hostID,
                   name: DiscoveredHost.displayName(info.name) ?? name,
                   address: HostAddress(host: host, port: port, lastIPv4: HostAddress.dotted(info.localAddress)))
    }
}

extension PairedServerInfo {
    /// Reads `/serverinfo` from the Mac's TLS listener on `port` at the IPv4
    /// address that answered `address`, presenting this device's identity
    /// and accepting only the Mac's certificate, as `tls` says.
    static func read(at address: AnsweringHost, port: UInt16, tls: PinnedTLS,
                     timeout: Duration) async throws(ExchangeError) -> PairedServerInfo {
        let reply = try await HTTPExchange.send(HTTPRequest.get("/serverinfo", [], host: address.dotted, port: port),
                                                to: address.endpoint(port), tls: tls, timeout: timeout,
                                                limit: ServerInfo.limit)
        guard reply.response.status == 200 else { throw .invalidReply }
        return try PairedServerInfo(HostReply(reply.response.body))
    }
}

extension ExchangeError {
    /// What a failed request means while looking for a paired Mac: unless
    /// this device stopped it, the Mac was not found.
    var whileFinding: HostCheckError {
        switch self {
        case .connection, .timedOut, .invalidReply, .pinRejected: .notFound
        case .localNetworkDenied: .localNetworkDenied
        case .cancelled: .cancelled
        case .setup: .failed
        }
    }
}
