import Foundation
import Network

/// The control stream of an open link: whole messages both ways, and the
/// pings that show whether the host is still there. It belongs to the queue
/// the stream runs on, as everything here does.
final class ControlChannel: @unchecked Sendable {
    /// Why nothing more can be read.
    enum Failure: Error, Equatable, Sendable {
        /// The host closed the stream, or the connection was lost.
        case closed
        /// The host sent something that no host sends.
        case malformed
        /// The host sent nothing for too long.
        case silent
        /// The pending control data reached the write limit.
        case backlog
    }

    /// The most bytes that wait to be sent. A host that stops reading can't
    /// make this device keep more.
    static let mostWaiting = 1 << 20

    private let stream: NWConnection
    private let queue: DispatchQueue
    private var deliver: ((Result<HostMessage, Failure>) -> Void)?
    private var writable = true
    private var waiting = 0
    private var lastHeard = ContinuousClock.now
    private var pings: UInt64 = 0
    private var timer: (any DispatchSourceTimer)?

    init(_ stream: NWConnection, on queue: DispatchQueue) {
        self.stream = stream
        self.queue = queue
    }

    deinit { timer?.cancel() }

    /// How long ago the host last said anything. Both ends ping, so a
    /// working link is never silent for much longer than that takes.
    var silence: Duration { lastHeard.duration(to: .now) }

    /// Reads until something fails, which it delivers last. Pings the host
    /// every `ping`, and fails once it has been silent for `limit`. Answers
    /// the host's own pings, and delivers neither those nor its answers.
    func start(ping: Duration, silence limit: Duration,
               _ deliver: @escaping (Result<HostMessage, Failure>) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        self.deliver = deliver
        lastHeard = .now
        readHeader()
        let timer = DispatchSource.makeTimerSource(queue: queue), interval = ping / .seconds(1)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, self.deliver != nil else { return }
            guard silence < limit else { return fail(.silent) }
            pings += 1
            send(.ping(pings))
        }
        self.timer = timer
        timer.activate()
    }

    /// Sends `message`, unless the channel is closed or the message is media
    /// of a length that none has.
    func send(_ message: ClientMessage) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard writable, let frame = try? message.frame() else { return }
        guard waiting + frame.count <= Self.mostWaiting else { return fail(.backlog) }
        waiting += frame.count
        // A stream that can't be written can't be read either, and reading
        // says why.
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        let tracked = controlWrites?.attempt(message, at: .now)
        #endif
        stream.send(content: frame, completion: .contentProcessed { [weak self] error in
            self?.waiting -= frame.count
            #if DAYLIGHT_SESSION_DIAGNOSTICS
            if let tracked { self?.controlWrites?.complete(tracked, succeeded: error == nil, at: .now) }
            #endif
        })
    }

    /// Reads and sends nothing more. What was sent before still goes out.
    func close() {
        dispatchPrecondition(condition: .onQueue(queue))
        #if DAYLIGHT_SESSION_DIAGNOSTICS && (targetEnvironment(simulator) || os(macOS))
        clientQUIC = nil
        #endif
        writable = false
        deliver = nil
        timer?.cancel()
        timer = nil
    }

    #if DAYLIGHT_SESSION_DIAGNOSTICS
    private(set) var readError: String?
    private(set) var controlWrites = ProcessInfo.processInfo.environment["DAYLIGHT_BENCHMARK"] == "1"
        ? ControlWriteDiagnostics() : nil

    #if targetEnvironment(simulator) || os(macOS)
    private(set) var clientQUIC: ClientQUICDiagnostics?

    func startClientQUIC() {
        guard controlWrites != nil, ClientQUICDiagnostics.enabled(in: ProcessInfo.processInfo.environment) else { return }
        clientQUIC = ClientQUICDiagnostics(stream, on: queue) { [weak self] now in
            self?.controlWrites?.summary(at: now)
        }
    }
    #endif

    // Keep numeric codes only. Error descriptions can include endpoint details.
    private func note(_ error: NWError?) {
        switch error {
        case .posix(let code): readError = "posix/\(code.rawValue)"
        case .dns(let code): readError = "dns/\(code)"
        case .tls(let code): readError = "tls/\(code)"
        case nil: break
        default: readError = "other"
        }
    }
    #endif

    private func readHeader() {
        stream.receive(minimumIncompleteLength: ControlFrame.headerSize, maximumLength: ControlFrame.headerSize) {
            [weak self] data, _, ended, error in
            guard let self, deliver != nil else { return }
            #if DAYLIGHT_SESSION_DIAGNOSTICS
            note(error)
            #endif
            // Every message has a payload, so a stream that ends with a
            // header is as closed as one that ends in it.
            guard !ended, let data, data.count == ControlFrame.headerSize else { return fail(.closed) }
            do { readPayload(of: try HostMessage.Header(data)) } catch { fail(.malformed) }
        }
    }

    private func readPayload(of header: HostMessage.Header) {
        stream.receive(minimumIncompleteLength: header.length, maximumLength: header.length) {
            [weak self] data, _, ended, error in
            guard let self, let deliver else { return }
            #if DAYLIGHT_SESSION_DIAGNOSTICS
            note(error)
            #endif
            guard let data, data.count == header.length else { return fail(.closed) }
            lastHeard = .now
            do {
                switch try HostMessage(header, payload: data) {
                case .ping(let number): send(.pong(number))
                case .pong: break
                case let message: deliver(.success(message))
                }
            } catch { return fail(.malformed) }
            // The end can come with the last message.
            if ended { return fail(.closed) }
            // The message may have closed the channel.
            if self.deliver != nil { readHeader() }
        }
    }

    /// Reports what went wrong, once. The owner can still send its ending.
    private func fail(_ failure: Failure) {
        let deliver = self.deliver
        self.deliver = nil
        timer?.cancel()
        timer = nil
        deliver?(.failure(failure))
    }
}
