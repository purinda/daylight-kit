import DaylightIdentity
import Foundation
import Network

/// Asks a paired host on this network to connect, over UDP, and hears where
/// it then listens for this device. A host that refuses says nothing.
///
/// A datagram can be lost, so the same request goes out again and again. The
/// host knows a repeat by its bytes and the port it comes from, and gives
/// the same answer, so one connection sends them all. A request that stays
/// unanswered gives way to a new one, as the host may have accepted it and
/// stopped listening. Only the newest can be answered: the host drops what
/// it was doing for this device when it accepts another.
///
/// Each request has a connection of its own. An empty datagram, which anyone
/// can send in the host's name, ends all reading on a connection, and so
/// costs one request rather than all of them.
final class LocalWake: @unchecked Sendable {
    /// The UDP port where a host hears requests.
    static let port: UInt16 = 47989
    /// How long a host listens for the device whose request it accepted.
    static let listening: Duration = .seconds(6)

    /// Where the host listens for this device.
    struct Offer: Equatable, Sendable {
        /// The host's address, and the port it chose for this device.
        let host: NWEndpoint
        /// This device's address, as the host saw it, and any port. The host
        /// takes the connection from no other address.
        let local: NWEndpoint
        /// The host listens at least until then. It accepted the request no
        /// earlier than this device first sent it.
        let expires: ContinuousClock.Instant
    }

    struct Timing: Sendable {
        /// Between two copies of one request.
        var repeats: Duration = .milliseconds(300)
        /// How long each request may go unanswered.
        var patience: Duration = .seconds(2)
        /// A host accepts at most sixteen a minute from one device.
        var requests = 3
    }

    typealias Outcome = Result<Offer, DirectConnectionError>

    private let queue = DispatchQueue(label: "app.daylight.kit.wake", qos: .userInitiated)
    private let host: UUID
    private let address: IPv4Address
    private let port: NWEndpoint.Port
    private let signer: PeerSigner
    private let timing: Timing
    // Everything below belongs to `queue`.
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var outcome: Outcome?
    /// The newest request's connection.
    private var connection: NWConnection?
    private var requests = 0

    /// Asks the host whose ID is `host` at `address` and `port`, signing as
    /// `signer`, this device's in its pairing with that host. Takes at most
    /// as long as `timing` allows its requests.
    static func ask(_ host: UUID, at address: IPv4Address, port: UInt16 = port, as signer: PeerSigner,
                    timing: Timing = Timing()) async throws(DirectConnectionError) -> Offer {
        guard address != .any, address != .broadcast, !address.isMulticast,
              let port = NWEndpoint.Port(rawValue: port), port != .any else { throw .unreachable }
        let wake = LocalWake(host, address, port, signer, timing)
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { wake.start($0) }
        } onCancel: {
            wake.cancel()
        }
        return try outcome.get()
    }

    private init(_ host: UUID, _ address: IPv4Address, _ port: NWEndpoint.Port, _ signer: PeerSigner,
                 _ timing: Timing) {
        self.host = host
        self.address = address
        self.port = port
        self.signer = signer
        self.timing = timing
    }

    private func start(_ continuation: CheckedContinuation<Outcome, Never>) {
        queue.async { [self] in
            if let outcome { return continuation.resume(returning: outcome) }
            self.continuation = continuation
            next()
        }
    }

    private func cancel() {
        queue.async { [self] in finish(.failure(.cancelled)) }
    }

    /// Gives up on the newest request, if any, and starts another.
    private func next() {
        guard outcome == nil else { return }
        guard requests < timing.requests else {
            return finish(.failure(localNetworkDenied ? .localNetworkDenied : .noAnswer))
        }
        requests += 1
        close()
        let connection = Self.connection(to: address, port: port)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, connection === self.connection else { return }
            switch Self.reaction(to: state, localNetworkDenied: localNetworkDenied) {
            case .ask: ask(on: connection)
            case .fail(let error): finish(.failure(error))
            case .none: break
            }
        }
        connection.start(queue: queue)
        queue.after(timing.patience) { [weak self] in self?.next() }
    }

    private var localNetworkDenied: Bool {
        connection?.currentPath?.unsatisfiedReason == .localNetworkDenied
    }

    /// Sends a new request on `connection` until it is answered or replaced.
    private func ask(on connection: NWConnection) {
        let wire: Data, request: WakeRequest, asked = ContinuousClock.now
        do {
            wire = try WakeRequest.make(by: signer, for: host)
            request = try WakeRequest(wire: wire)
        } catch { return finish(.failure(.failed)) }
        receive(on: connection) { [weak self] data in
            self?.offer(in: data, to: request, asked: asked, on: connection)
        }
        send(wire, on: connection)
    }

    private func send(_ wire: Data, on connection: NWConnection) {
        guard connection === self.connection else { return }
        // A datagram that could not be sent is like one that was lost.
        connection.send(content: wire, completion: .idempotent)
        queue.after(timing.repeats) { [weak self] in self?.send(wire, on: connection) }
    }

    /// Reads until `offer` finds the host's answer, whatever else arrives.
    private func receive(on connection: NWConnection, _ offer: @escaping @Sendable (Data) -> Offer?) {
        connection.receiveMessage { [weak self] data, _, _, _ in
            // Without data, nothing more can be read from this connection.
            guard let self, connection === self.connection, let data else { return }
            if let offer = offer(data) { return finish(.success(offer)) }
            receive(on: connection, offer)
        }
    }

    private func offer(in data: Data, to request: WakeRequest, asked: ContinuousClock.Instant,
                       on connection: NWConnection) -> Offer? {
        guard let answer = try? WakeAnswer(wire: data, to: request, verifier: signer.verifier),
              let port = NWEndpoint.Port(rawValue: answer.port),
              case .hostPort(let local, _)? = connection.currentPath?.localEndpoint else { return nil }
        return Offer(host: .hostPort(host: .ipv4(address), port: port), local: .hostPort(host: local, port: .any),
                     expires: asked + Self.listening)
    }

    private func close() {
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    private func finish(_ result: Outcome) {
        guard outcome == nil else { return }
        outcome = result
        close()
        continuation?.resume(returning: result)
        continuation = nil
    }
}

extension LocalWake {
    /// A connection for one request. It never uses the mobile network. With
    /// Wi-Fi off, a private address could have a route there, and the signed
    /// request would leave this network for no one to answer.
    static func connection(to address: IPv4Address, port: NWEndpoint.Port) -> NWConnection {
        let parameters = NWParameters.udp
        parameters.prohibitedInterfaceTypes = [.cellular]
        return NWConnection(host: .ipv4(address), port: port, using: parameters)
    }

    /// What asking does when its connection's state changes.
    enum Reaction: Equatable {
        case ask
        case fail(DirectConnectionError)
        case none
    }

    /// Asks once the connection is ready. One that waits for Local Network
    /// access keeps waiting, and goes on once the user allows it. Waiting for
    /// anything else fails at once, as nothing will change it in time.
    static func reaction(to state: NWConnection.State, localNetworkDenied: Bool) -> Reaction {
        switch state {
        case .ready: .ask
        case .waiting where localNetworkDenied: .none
        case .waiting, .failed: .fail(localNetworkDenied ? .localNetworkDenied : .unreachable)
        case .cancelled: .fail(.cancelled)
        default: .none
        }
    }
}

extension DispatchQueue {
    /// Runs `work` on this queue once `delay` has passed.
    func after(_ delay: Duration, _ work: @escaping @Sendable () -> Void) {
        let (seconds, attoseconds) = delay.components
        asyncAfter(deadline: .now() + .seconds(Int(seconds)) + .nanoseconds(Int(attoseconds / 1_000_000_000)),
                   execute: work)
    }
}
