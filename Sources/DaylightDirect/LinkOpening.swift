import CryptoKit
import DaylightIdentity
import Foundation
import Network
import Security

/// Opens one QUIC connection to a paired host, on which each end has proved
/// that it is the other's pairing.
///
/// The host proves its pairing identity on LAN or the one-use identity
/// authenticated by its signed Internet acceptance.
/// This device's own is presented after that and to no one else. A host
/// takes the connection once this device has said ``hello`` on the control
/// stream, and says so with ``welcome``.
final class LinkOpening: @unchecked Sendable {
    /// Why a connection did not become a link.
    enum Failure: Error, Equatable, Sendable {
        /// The connection failed, or the host closed it.
        case network
        /// Another certificate than the paired host's.
        case untrusted
        /// The host took the connection, but not as a Daylight host does.
        case notDaylight
        /// Not open in time. A connection that fails before each end has
        /// proved itself ends this way too, as the system doesn't report it.
        case timedOut
        case cancelled
        /// This device's key could not be used.
        case identity
    }

    typealias Outcome = Result<DirectLink, Failure>

    static let alpn = "daylight-direct/1"
    static let hello = Data("DLDC1".utf8)
    static let welcome = Data("DLDH1".utf8)

    /// The connection's own queue: Network.framework makes its streams there.
    /// The open link keeps it, for the desktop's input and media.
    private let queue = DispatchQueue(label: "app.daylight.kit.link", qos: .userInteractive)
    private let host: NWEndpoint
    private let local: NWEndpoint
    private let identity: DeviceIdentity
    private let pin: Pin
    private let timeout: Duration
    // Everything below belongs to `queue`.
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var outcome: Outcome?
    private var group: NWConnectionGroup?
    private var control: NWConnection?
    private var datagrams: NWConnection?
    /// The host proved the certificate specified for this connection.
    private var trusted = false
    /// The host asked for this device's certificate, and got it.
    private var presented = false

    enum Pin: Sendable {
        case pairing(Data)
        case internetSHA256(Data)

        func accepts(_ certificate: Data) -> Bool {
            switch self {
            case .pairing(let expected): certificate == expected
            case .internetSHA256(let digest): Data(SHA256.hash(data: certificate)) == digest
            }
        }

        var allowsCellular: Bool {
            if case .internetSHA256 = self { return true }
            return false
        }
    }

    /// Connects to `host` from the address of `local`, presenting `identity`
    /// and accepting only `certificate`, the paired host's.
    static func open(to host: NWEndpoint, from local: NWEndpoint, as identity: DeviceIdentity,
                     expecting certificate: Data, timeout: Duration) async throws(Failure) -> DirectLink {
        try await open(to: host, from: local, as: identity, pin: .pairing(certificate), timeout: timeout)
    }

    static func open(to host: NWEndpoint, from local: NWEndpoint, as identity: DeviceIdentity,
                     pin: Pin, timeout: Duration) async throws(Failure) -> DirectLink {
        let opening = LinkOpening(host, local, identity, pin, timeout)
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { opening.start($0) }
        } onCancel: {
            opening.cancel()
        }
        return try outcome.get()
    }

    private init(_ host: NWEndpoint, _ local: NWEndpoint, _ identity: DeviceIdentity, _ pin: Pin,
                 _ timeout: Duration) {
        self.host = host
        self.local = local
        self.identity = identity
        self.pin = pin
        self.timeout = timeout
    }

    private func start(_ continuation: CheckedContinuation<Outcome, Never>) {
        queue.async { [self] in
            if let outcome { return continuation.resume(returning: outcome) }
            self.continuation = continuation
            guard let own = (try? identity.tlsIdentity()).flatMap({ sec_identity_create($0) }) else {
                return finish(.failure(.identity))
            }
            queue.after(timeout) { [weak self] in self?.finish(.failure(.timedOut)) }
            let group = NWConnectionGroup(with: NWMultiplexGroup(to: host), using: parameters(presenting: own))
            self.group = group
            // A host opens no streams, but without this the group sends nothing.
            group.newConnectionHandler = { $0.cancel() }
            group.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready: self?.openControl()
                case .failed, .cancelled: self?.finish(.failure(.network))
                // A healthy connection says for a moment that it waits, as if
                // the network were down. Only the timeout ends a wait.
                default: break
                }
            }
            group.start(queue: queue)
        }
    }

    private func cancel() {
        queue.async { [self] in finish(.failure(.cancelled)) }
    }

    private func parameters(presenting own: sec_identity_t) -> NWParameters {
        let quic = NWProtocolQUIC.Options(alpn: [Self.alpn])
        quic.direction = .bidirectional
        // The group's own stream, the control stream and one to spare.
        quic.initialMaxStreamsBidirectional = 3
        quic.initialMaxStreamsUnidirectional = 0
        quic.maxDatagramFrameSize = 1200
        #if DAYLIGHT_SESSION_DIAGNOSTICS && (targetEnvironment(simulator) || os(macOS))
        Self.applyBenchmarkMTU(to: quic, from: local, peer: host, environment: ProcessInfo.processInfo.environment)
        #endif
        let tls = quic.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(tls, .TLSv13)
        // Both ends prove themselves again on every connection.
        sec_protocol_options_set_tls_resumption_enabled(tls, false)
        sec_protocol_options_set_tls_tickets_enabled(tls, false)
        sec_protocol_options_set_peer_authentication_required(tls, true)
        sec_protocol_options_set_verify_block(tls, { [weak self, pin] _, trust, complete in
            let trust = sec_trust_copy_ref(trust).takeRetainedValue()
            // Nothing that a stranger's certificate names is ever fetched.
            SecTrustSetNetworkFetchAllowed(trust, false)
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
            let trusted = chain?.first.map { pin.accepts(SecCertificateCopyData($0) as Data) } ?? false
            self?.trusted = trusted
            complete(trusted)
            if !trusted { self?.finish(.failure(.untrusted)) }
        }, queue)
        sec_protocol_options_set_challenge_block(tls, { [weak self] _, reply in
            guard let self, trusted else { return reply(nil) }
            presented = true
            reply(own)
        }, queue)
        return Self.parameters(quic, from: local, allowsCellular: pin.allowsCellular)
    }

    #if DAYLIGHT_SESSION_DIAGNOSTICS && (targetEnvironment(simulator) || os(macOS))
    /// Advertise the receive limit to the peer before QUIC negotiates its
    /// packet size. This bounds the outer UDP payload, including QUIC overhead.
    static func applyBenchmarkMTU(to quic: NWProtocolQUIC.Options, from local: NWEndpoint,
                                  peer: NWEndpoint, environment: [String: String]) {
        guard environment["DAYLIGHT_BENCHMARK"] == "1", environment["DAYLIGHT_BENCHMARK_MTU"] == "1500",
              case .hostPort(.ipv4(.loopback), _) = local,
              case .hostPort(.ipv4(.loopback), _) = peer else { return }
        quic.maxUDPPayloadSize = 1500 - 20 - 8 // MTU less the IPv4 and UDP headers.
    }
    #endif

    /// LAN links never use the mobile network. Internet links use either
    /// the mapped port directly or a loopback endpoint tied to that port.
    static func parameters(_ quic: NWProtocolQUIC.Options, from local: NWEndpoint,
                           allowsCellular: Bool = false) -> NWParameters {
        let parameters = NWParameters(quic: quic)
        parameters.requiredLocalEndpoint = local
        if !allowsCellular { parameters.prohibitedInterfaceTypes = [.cellular] }
        parameters.preferNoProxies = true
        parameters.setPrivacyContext(.init(description: "app.daylight.kit.link"))
        return parameters
    }

    /// The control stream is the first that this device opens itself. The
    /// group has one of its own, which nothing uses.
    private func openControl() {
        guard outcome == nil, control == nil else { return }
        guard presented else { return finish(.failure(.notDaylight)) }
        guard let control = group?.extract() else { return finish(.failure(.network)) }
        self.control = control
        start(control) { [weak self] in self?.openDatagrams() }
    }

    private func openDatagrams() {
        guard outcome == nil, datagrams == nil else { return }
        let options = NWProtocolQUIC.Options()
        options.isDatagram = true
        guard let datagrams = group?.extract(using: options) else { return finish(.failure(.network)) }
        self.datagrams = datagrams
        start(datagrams) { [weak self, weak datagrams] in
            let quic = datagrams?.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
            guard let quic, quic.usableDatagramFrameSize >= DirectLink.longestDatagram else {
                self?.finish(.failure(.notDaylight))
                return
            }
            self?.greet()
        }
    }

    private func start(_ connection: NWConnection, _ ready: @escaping @Sendable () -> Void) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: ready()
            case .failed, .cancelled: self?.finish(.failure(.network))
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func greet() {
        control?.send(content: Self.hello, completion: .idempotent)
        control?.receive(minimumIncompleteLength: Self.welcome.count, maximumLength: Self.welcome.count) {
            [weak self] data, _, _, _ in
            switch data {
            case Self.welcome: self?.succeed()
            case nil: self?.finish(.failure(.network))
            default: self?.finish(.failure(.notDaylight))
            }
        }
    }

    private func succeed() {
        guard outcome == nil, let group, let control, let datagrams else { return }
        group.stateUpdateHandler = nil
        control.stateUpdateHandler = nil
        datagrams.stateUpdateHandler = nil
        (self.group, self.control, self.datagrams) = (nil, nil, nil)
        finish(.success(DirectLink(group, control: control, datagrams: datagrams, queue: queue)))
    }

    private func finish(_ result: Outcome) {
        guard outcome == nil else { return }
        outcome = result
        datagrams?.forceCancel()
        control?.forceCancel()
        group?.cancel()
        continuation?.resume(returning: result)
        continuation = nil
    }
}
