import Dispatch
import Foundation
import Network
import Security

/// The client certificate a TLS request presents, and the only server
/// certificate it accepts.
struct PinnedTLS: @unchecked Sendable {
    // A SecIdentity is immutable once made.
    let identity: SecIdentity
    let server: Data
}

/// One request on its own connection, which the host closes after it
/// answers. The request is sent whole and the write side stays open: the
/// host withdraws a pairing request held for its owner if the connection
/// sends anything more or ends.
final class HTTPExchange: @unchecked Sendable {
    struct Reply: Sendable {
        let response: HTTPResponse
        /// The address the connection reached.
        let remote: NWEndpoint?
    }

    typealias Outcome = Result<Reply, ExchangeError>

    /// The longest reply read unless a request asks for less. A host's
    /// replies are a few kilobytes.
    static let limit = 64 * 1024

    private let queue = DispatchQueue(label: "app.daylight.kit.pairing")
    private let endpoint: NWEndpoint
    private let request: Data
    private let tls: PinnedTLS?
    private let timeout: Duration
    private let limit: Int
    // Everything below belongs to `queue`.
    private var connection: NWConnection?
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var outcome: Outcome?
    private var received = Data()
    private var remote: NWEndpoint?
    private var pinRejected = false
    private var timer: DispatchWorkItem?

    /// Sends `request` to `endpoint` over IPv4, the only family a host
    /// listens on, and reads a reply of at most `limit` bytes. Gives up
    /// with ``ExchangeError/timedOut`` once `timeout` has passed, and with
    /// ``ExchangeError/cancelled`` when the task is cancelled.
    ///
    /// A connection that waits only for Local Network access goes on
    /// waiting, since the system may still be asking the user. If access
    /// is still denied when `timeout` passes, the request fails with
    /// ``ExchangeError/localNetworkDenied``.
    static func send(_ request: Data, to endpoint: NWEndpoint, tls: PinnedTLS? = nil, timeout: Duration,
                     limit: Int = limit) async throws(ExchangeError) -> Reply {
        let exchange = HTTPExchange(request, endpoint, tls, timeout, limit)
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { exchange.start($0) }
        } onCancel: {
            exchange.cancel()
        }
        return try outcome.get()
    }

    private init(_ request: Data, _ endpoint: NWEndpoint, _ tls: PinnedTLS?, _ timeout: Duration, _ limit: Int) {
        self.request = request
        self.endpoint = endpoint
        self.tls = tls
        self.timeout = timeout
        self.limit = limit
    }

    private func start(_ continuation: CheckedContinuation<Outcome, Never>) {
        queue.async { [self] in
            if let outcome { return continuation.resume(returning: outcome) }
            self.continuation = continuation
            let connection: NWConnection
            do throws(ExchangeError) { connection = try makeConnection() } catch { return finish(.failure(error)) }
            self.connection = connection
            let timer = DispatchWorkItem { [weak self] in
                guard let self else { return }
                finish(.failure(Self.expiry(localNetworkDenied: localNetworkDenied)))
            }
            self.timer = timer
            let (seconds, attoseconds) = timeout.components
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(seconds) * 1_000_000_000
                + Int(attoseconds / 1_000_000_000)), execute: timer)
            connection.stateUpdateHandler = { [weak self] state in self?.update(state) }
            connection.start(queue: queue)
        }
    }

    private func cancel() {
        queue.async { [self] in finish(.failure(.cancelled)) }
    }

    private func makeConnection() throws(ExchangeError) -> NWConnection {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        var security: NWProtocolTLS.Options?
        if let tls {
            guard let identity = sec_identity_create(tls.identity) else { throw .setup }
            let options = NWProtocolTLS.Options()
            let protocolOptions = options.securityProtocolOptions
            sec_protocol_options_set_local_identity(protocolOptions, identity)
            sec_protocol_options_set_min_tls_protocol_version(protocolOptions, .TLSv12)
            sec_protocol_options_set_verify_block(protocolOptions, { [weak self] _, trust, complete in
                let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue())
                let leaf = (chain as? [SecCertificate])?.first.map { SecCertificateCopyData($0) as Data }
                guard leaf == tls.server else {
                    self?.pinRejected = true
                    return complete(false)
                }
                complete(true)
            }, queue)
            security = options
        }
        return Self.connection(to: endpoint, tls: security, tcp: tcp)
    }

    private var localNetworkDenied: Bool {
        connection?.currentPath?.unsatisfiedReason == .localNetworkDenied
    }

    private func update(_ state: NWConnection.State) {
        switch Self.reaction(to: state, pinRejected: pinRejected, localNetworkDenied: localNetworkDenied) {
        case .send:
            remote = connection?.currentPath?.remoteEndpoint
            connection?.send(content: request, completion: .contentProcessed { [weak self] error in
                guard let self, error != nil else { return }
                finish(.failure(Self.failure(pinRejected: pinRejected, localNetworkDenied: localNetworkDenied)))
            })
            receive()
        case .fail(let error):
            finish(.failure(error))
        case .none:
            break
        }
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: limit + 1) {
            [weak self] data, _, isComplete, error in
            guard let self, outcome == nil else { return }
            if let data { received.append(data) }
            do throws(ExchangeError) {
                if let response = try HTTPResponse.parse(received, limit: limit) {
                    return finish(.success(Reply(response: response, remote: remote)))
                }
            } catch {
                return finish(.failure(error))
            }
            if error != nil || isComplete {
                return finish(.failure(Self.failure(pinRejected: pinRejected, localNetworkDenied: localNetworkDenied)))
            }
            receive()
        }
    }

    private func finish(_ result: Outcome) {
        guard outcome == nil else { return }
        outcome = result
        timer?.cancel()
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        continuation?.resume(returning: result)
        continuation = nil
    }
}

extension HTTPExchange {
    /// A connection to `endpoint` over IPv4 that never uses the mobile
    /// network. With Wi-Fi off, a private address could have a route there,
    /// and the request would leave this network for no one to answer.
    static func connection(to endpoint: NWEndpoint, tls: NWProtocolTLS.Options?,
                           tcp: NWProtocolTCP.Options) -> NWConnection {
        let parameters = NWParameters(tls: tls, tcp: tcp)
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        parameters.prohibitedInterfaceTypes = [.cellular]
        return NWConnection(to: endpoint, using: parameters)
    }

    /// What a request does when its connection's state changes.
    enum Reaction: Equatable {
        case send
        case fail(ExchangeError)
        case none
    }

    /// Sends once the connection is ready. A connection waiting for Local
    /// Network access keeps waiting, and goes on once the user allows it.
    /// Waiting for anything else fails at once: nothing will change it in
    /// time, and a mistyped address should say so quickly.
    static func reaction(to state: NWConnection.State, pinRejected: Bool, localNetworkDenied: Bool) -> Reaction {
        switch state {
        case .ready: .send
        case .waiting where localNetworkDenied && !pinRejected: .none
        case .waiting, .failed: .fail(failure(pinRejected: pinRejected, localNetworkDenied: localNetworkDenied))
        case .cancelled: .fail(.cancelled)
        default: .none
        }
    }

    /// Why a connection could not be used.
    static func failure(pinRejected: Bool, localNetworkDenied: Bool) -> ExchangeError {
        pinRejected ? .pinRejected : localNetworkDenied ? .localNetworkDenied : .connection
    }

    /// Why a request ran out of time: Local Network access was never
    /// allowed, or no reply came.
    static func expiry(localNetworkDenied: Bool) -> ExchangeError {
        localNetworkDenied ? .localNetworkDenied : .timedOut
    }
}
