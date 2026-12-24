import Foundation
import Network
import os

/// An open connection to a paired Mac, on which each end has proved that it
/// is the other's pairing. It carries nothing until a session is launched
/// over it. Letting go of it closes it.
public final class DirectLink: @unchecked Sendable {
    /// The most bytes one datagram carries, whichever end sends it.
    static let longestDatagram = 1152

    /// The stream for control messages. The host has welcomed this device on
    /// it, and nothing else has been sent.
    let control: NWConnection
    private let group: NWConnectionGroup
    private let datagrams: NWConnection
    /// Where the connection's streams are made, and where everything that
    /// arrives on the control stream and the datagrams is handed over.
    let queue: DispatchQueue
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var closed = false
        var spare: NWConnection?
        var path: MappedQUICPath?
    }

    init(_ group: NWConnectionGroup, control: NWConnection, datagrams: NWConnection, queue: DispatchQueue) {
        self.group = group
        self.control = control
        self.datagrams = datagrams
        self.queue = queue
    }

    deinit { close() }

    func retainPath(_ path: MappedQUICPath) {
        state.withLock { if !$0.closed { $0.path = path } }
    }

    /// Closes the connection and everything on it. The host learns at once.
    func close() {
        let spare = state.withLock { state in
            state.closed = true
            state.path = nil
            defer { state.spare = nil }
            return state.spare
        }
        spare?.forceCancel()
        datagrams.forceCancel()
        control.forceCancel()
        group.cancel()
    }

    /// Passes on the next datagram, or nil once this device has closed the
    /// link. Ask again for the one after it: the system drops those nobody
    /// asks for in time. When the host closes the link, only the control
    /// stream says so at once. This may wait half a minute longer.
    func receiveDatagram(_ completion: @escaping @Sendable (Data?) -> Void) {
        datagrams.receiveMessage { data, _, _, _ in completion(data) }
    }

    /// A failed extraction has not created a stream on either side. Once
    /// a stream exists, even a failed handshake consumes the single grant.
    var canOpenStream: Bool {
        state.withLock { !$0.closed && $0.spare == nil }
    }

    /// Opens the spare stream, for whoever shares this link, and starts it
    /// on `queue`. It ends with the link.
    func openStream(on queue: DispatchQueue,
                    timeout: Duration = .seconds(5)) async throws(LinkOpening.Failure) -> NWConnection {
        guard !Task.isCancelled else { throw .cancelled }
        let made = await withCheckedContinuation { continuation in
            // Only on the group's queue does it make a stream.
            self.queue.async { [self] in
                continuation.resume(returning: state.withLock { state -> NWConnection? in
                    guard !state.closed, state.spare == nil else { return nil }
                    state.spare = group.extract()
                    return state.spare
                })
            }
        }
        guard let made else { throw .network }
        let opening = StreamOpening(made, queue)
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { opening.start(timeout, $0) }
        } onCancel: {
            opening.cancel()
        }
        return try outcome.get()
    }
}

/// Starts one stream of an open connection and waits until it can be used.
private final class StreamOpening: @unchecked Sendable {
    typealias Outcome = Result<NWConnection, LinkOpening.Failure>

    private let stream: NWConnection
    private let queue: DispatchQueue
    // Everything below belongs to `queue`.
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var outcome: Outcome?

    init(_ stream: NWConnection, _ queue: DispatchQueue) {
        self.stream = stream
        self.queue = queue
    }

    func start(_ timeout: Duration, _ continuation: CheckedContinuation<Outcome, Never>) {
        queue.async { [self] in
            if let outcome { return continuation.resume(returning: outcome) }
            self.continuation = continuation
            stream.stateUpdateHandler = { [self] state in
                switch state {
                case .ready: finish(.success(stream))
                case .failed, .cancelled: finish(.failure(.network))
                // Only the timeout ends a wait, as for the link itself.
                default: break
                }
            }
            queue.after(timeout) { [weak self] in self?.finish(.failure(.timedOut)) }
            stream.start(queue: queue)
        }
    }

    func cancel() {
        queue.async { [self] in finish(.failure(.cancelled)) }
    }

    private func finish(_ result: Outcome) {
        guard outcome == nil else { return }
        outcome = result
        stream.stateUpdateHandler = nil
        if case .failure = result { stream.forceCancel() }
        continuation?.resume(returning: result)
        continuation = nil
    }
}
