import Foundation
import os
@testable import DaylightAccount

/// A coordinator stand-in reached through URLProtocol, so no request leaves
/// the process. Each stub has its own host name, which keeps tests that run
/// in parallel apart.
final class StubCoordinator: Sendable {
    struct Reply: Sendable {
        var status: Int
        var headers: [String: String] = ["Content-Type": "application/json"]
        var body = Data()
        /// Held until the gate opens.
        var gate: Gate?
        var failure: URLError.Code?
        /// Runs when the request arrives, before it is answered.
        var arrival: (@Sendable () -> Void)?

        func whenItArrives(_ action: @escaping @Sendable () -> Void) -> Reply {
            var reply = self
            reply.arrival = action
            return reply
        }

        static func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, headers: ["Content-Type": "application/json"].merging(headers) { $1 },
                  body: Data(text.utf8))
        }

        static func empty(_ status: Int, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, headers: headers)
        }

        static func failing(_ code: URLError.Code) -> Reply {
            Reply(status: 0, failure: code)
        }
    }

    struct Recorded: Sendable {
        let method: String
        let path: String
        let query: String?
        let headers: [String: String]
        let body: Data
    }

    let origin: CoordinatorOrigin
    private let host: String
    private let replies: OSAllocatedUnfairLock<[Reply]>
    private let fallback: Reply
    private let log = OSAllocatedUnfairLock(initialState: [Recorded]())

    /// Answers requests with `replies` in order, then with `fallback`.
    init(_ replies: [Reply], fallback: Reply = .empty(500)) throws {
        host = "\(UUID().uuidString.lowercased()).coordinator.test"
        origin = try CoordinatorOrigin(URL(string: "https://\(host)")!)
        self.replies = OSAllocatedUnfairLock(initialState: replies)
        self.fallback = fallback
        Self.registry.withLock { $0[host] = Entry(coordinator: self) }
    }

    deinit {
        let host = self.host
        Self.registry.withLock { _ = $0.removeValue(forKey: host) }
    }

    var requests: [Recorded] { log.withLock { $0 } }

    /// Answers the next requests with `more`, after any replies still left.
    func reply(with more: [Reply]) { replies.withLock { $0 += more } }

    /// Waits up to `timeout` for at least `count` requests.
    func waitForRequests(_ count: Int, timeout: TimeInterval = 5) async -> [Recorded] {
        let deadline = Date().addingTimeInterval(timeout)
        while requests.count < count, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return requests
    }

    fileprivate func answer(_ received: Recorded) -> Reply {
        log.withLock { $0.append(received) }
        return replies.withLock { $0.isEmpty ? fallback : $0.removeFirst() }
    }

    fileprivate static func coordinator(for host: String?) -> StubCoordinator? {
        guard let host else { return nil }
        return registry.withLock { $0[host]?.coordinator }
    }

    private struct Entry: Sendable { weak var coordinator: StubCoordinator? }
    private static let registry = OSAllocatedUnfairLock(initialState: [String: Entry]())
}

final class StubProtocol: URLProtocol, @unchecked Sendable {
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    override class func canInit(with request: URLRequest) -> Bool {
        StubCoordinator.coordinator(for: request.url?.host) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let coordinator = StubCoordinator.coordinator(for: url.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let reply = coordinator.answer(.init(method: request.httpMethod ?? "GET", path: url.path, query: url.query,
                                             headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request)))
        reply.arrival?()
        guard let gate = reply.gate else { return deliver(reply, for: url) }
        // A held reply still arrives on the loading thread, and only if
        // loading has not stopped by then.
        let loop = LoadingLoop(loop: CFRunLoopGetCurrent(), mode: (RunLoop.current.currentMode ?? .default).rawValue)
        gate.whenOpen { [self] in
            CFRunLoopPerformBlock(loop.loop, loop.mode as CFString) {
                guard !self.stopped.withLock({ $0 }) else { return }
                self.deliver(reply, for: url)
            }
            CFRunLoopWakeUp(loop.loop)
        }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
    }

    private func deliver(_ reply: StubCoordinator.Reply, for url: URL) {
        if let failure = reply.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                       headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    /// URLProtocol sees a request's body only as a stream.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// The loading thread's run loop. Core Foundation documents
/// `CFRunLoopPerformBlock` and `CFRunLoopWakeUp` as safe from any thread.
private struct LoadingLoop: @unchecked Sendable {
    let loop: CFRunLoop
    let mode: String
}

/// Holds a reply until a test opens it.
final class Gate: Sendable {
    private struct State {
        var open = false
        var waiting: [@Sendable () -> Void] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func open() {
        let waiting = state.withLock { state in
            state.open = true
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0() }
    }

    func whenOpen(_ action: @escaping @Sendable () -> Void) {
        let now = state.withLock { state in
            if state.open { return true }
            state.waiting.append(action)
            return false
        }
        if now { action() }
    }
}

/// Records the delays a client would have slept, without sleeping.
final class PauseRecorder: Sendable {
    private let delays = OSAllocatedUnfairLock(initialState: [Duration]())
    var recorded: [Duration] { delays.withLock { $0 } }
    var retries: Retries {
        Retries(pause: { [delays] delay in delays.withLock { $0.append(delay) } }, random: { 0.5 })
    }
}

/// A device's clocks, which move only when a test moves them or a pause
/// passes, at once.
final class SyntheticClock: Sendable {
    private struct State {
        var now: Date
        var steady = Duration.zero
        var pauses: [Duration] = []
        var beforePause: (@Sendable () -> Void)?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(now: Date) { state = OSAllocatedUnfairLock(initialState: State(now: now)) }

    var now: Date { state.withLock { $0.now } }
    var pauses: [Duration] { state.withLock { $0.pauses } }

    func pass(_ time: Duration) {
        state.withLock { state in
            state.steady += time
            state.now += TimeInterval(time.components.seconds)
        }
    }

    /// Moves only the time of day, as a person can.
    func move(by seconds: TimeInterval) { state.withLock { $0.now += seconds } }

    func beforeEachPause(_ action: @escaping @Sendable () -> Void) { state.withLock { $0.beforePause = action } }

    var device: DeviceClock {
        DeviceClock(now: { [self] in now }, steady: { [self] in state.withLock { $0.steady } }, pause: { [self] time in
            state.withLock { $0.beforePause }?()
            try Task.checkCancellation()
            state.withLock { $0.pauses.append(time) }
            pass(time)
        })
    }
}

let validToken = try! SessionToken(String(repeating: "ab", count: 32))
