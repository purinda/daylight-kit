import DaylightIdentity
import Foundation
import Network
import Security

/// Why a paired Mac was not found at an address.
enum HostCheckError: Error, Equatable, Sendable {
    /// Nothing at the address proved that it is a paired Mac. Nothing may
    /// answer there, another device may, or the Mac may no longer trust
    /// this device.
    case notFound
    /// Local Network access is off for this app.
    case localNetworkDenied
    /// The task was cancelled.
    case cancelled
    /// This device could not make its TLS identity.
    case failed
}

/// Looks for paired Macs at one address, and finds one only if it proves
/// that it is that Mac. Nothing is accepted on the address alone.
///
/// It reads the anonymous `/serverinfo` there once, for the host's ID and
/// TLS port, and goes on only if the ID is a paired Mac's. Nothing
/// authenticates that ID, so it only chooses which certificate to expect.
/// Then, over TLS to the IPv4 address that answered, it presents this
/// device's identity and accepts only that Mac's certificate. A host with
/// another certificate never receives this device's. Over that connection
/// the Mac must say that it trusts this device, and give the same ID, the
/// same TLS port, and the address that answered as the one it serves on.
struct PairedHostCheck: Sendable {
    private let identity: DeviceIdentity
    private let requestTimeout: Duration

    init(identity: DeviceIdentity, requestTimeout: Duration = .seconds(10)) {
        self.identity = identity
        self.requestTimeout = requestTimeout
    }

    /// Looks at `host`, a host name or IPv4 address, on the pairing port
    /// `port`, for the paired Mac whose ID answers there. `certificates`
    /// holds each paired Mac's certificate by its ID. Returns what the Mac
    /// says over the pinned connection.
    func find(among certificates: [UUID: Data], host: String,
              port: UInt16) async throws(HostCheckError) -> PairedServerInfo {
        guard !host.isEmpty, let target = NWEndpoint.Port(rawValue: port), port != 0 else { throw .notFound }
        let tls: SecIdentity
        do throws(IdentityError) { tls = try identity.tlsIdentity() } catch { throw .failed }

        let first: HTTPExchange.Reply
        do throws(ExchangeError) {
            first = try await HTTPExchange.send(HTTPRequest.get("/serverinfo", [], host: host, port: port),
                                                to: .hostPort(host: NWEndpoint.Host(host), port: target),
                                                timeout: requestTimeout, limit: ServerInfo.limit)
        } catch {
            throw error.whileFinding
        }
        guard first.response.status == 200, let info = try? ServerInfo(HostReply(first.response.body)),
              let certificate = certificates[info.id], case .hostPort(.ipv4(let address), _)? = first.remote else {
            throw .notFound
        }

        let paired: PairedServerInfo
        do throws(ExchangeError) {
            paired = try await PairedServerInfo.read(from: .ipv4(address),
                                                     header: address.rawValue.map(String.init).joined(separator: "."),
                                                     port: info.httpsPort,
                                                     tls: PinnedTLS(identity: tls, server: certificate),
                                                     timeout: requestTimeout)
        } catch {
            throw error.whileFinding
        }
        guard paired.id == info.id, paired.httpsPort == info.httpsPort, paired.localAddress == address.rawValue else {
            throw .notFound
        }
        return paired
    }
}

extension PairedServerInfo {
    /// Reads `/serverinfo` from the Mac's TLS listener at `host` and `port`,
    /// presenting this device's identity and accepting only the Mac's
    /// certificate, as `tls` says. `header` is the Host header's host part.
    static func read(from host: NWEndpoint.Host, header: String, port: UInt16, tls: PinnedTLS,
                     timeout: Duration) async throws(ExchangeError) -> PairedServerInfo {
        let reply = try await HTTPExchange.send(HTTPRequest.get("/serverinfo", [], host: header, port: port),
                                                to: .hostPort(host: host, port: NWEndpoint.Port(rawValue: port) ?? .any),
                                                tls: tls, timeout: timeout, limit: ServerInfo.limit)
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
