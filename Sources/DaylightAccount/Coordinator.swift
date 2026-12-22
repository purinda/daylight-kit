import Foundation
import os

/// Errors keep only a status or a URL error code, never a request, a URL or
/// a credential.
public enum AccountError: Error, Equatable, Sendable {
    case invalidOrigin
    case invalidCredential
    case invalidHost
    case invalidRequest
    case invalidPayload
    case invalidResponse
    case responseTooLarge
    /// The coordinator refused the sign-in: its nonce was used or too old,
    /// or Apple didn't confirm the code. Start again with a new nonce.
    case signInRefused
    /// The person confirmed deleting the account with a different Apple
    /// Account, so nothing was deleted.
    case differentAppleAccount
    /// The coordinator no longer accepts this device's session, or this
    /// device no longer keeps it.
    case notSignedIn
    case httpStatus(Int)
    case transport(URLError.Code)
    /// This device's Keychain refused, with this status. That is
    /// `errSecInteractionNotAllowed` until this device is first unlocked
    /// after it starts.
    case keychain(OSStatus)
    /// This device has signed out and forgotten its session, but the
    /// coordinator didn't confirm that it ended. Nobody holds the session
    /// any more, and it ends by itself when it expires.
    case signOutNotConfirmed
}

/// The coordinator's HTTPS origin, such as `https://daylight.example`,
/// written one way: in lowercase, without the default port or a path.
/// Cleartext is accepted only for a test coordinator on this device.
public struct CoordinatorOrigin: Hashable, Sendable {
    public let url: URL

    public init(_ url: URL) throws(AccountError) {
        guard url.baseURL == nil,
              var origin = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = origin.percentEncodedHost, !host.isEmpty, !host.contains("%"),
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.percentEncodedPath.isEmpty || origin.percentEncodedPath == "/",
              (1...65535).contains(origin.port ?? 443) else { throw .invalidOrigin }
        origin.scheme = origin.scheme?.lowercased()
        origin.percentEncodedHost = host.lowercased()
        switch origin.scheme {
        case "https":
            if origin.port == 443 { origin.port = nil }
        case "http":
            guard host == "127.0.0.1", let port = origin.port, port >= 1024 else { throw .invalidOrigin }
        default:
            throw .invalidOrigin
        }
        origin.path = ""
        guard let normalized = origin.url else { throw .invalidOrigin }
        self.url = normalized
    }

    /// The origin an app was built for, as its build settings name it:
    /// `https://` and a host name, written exactly so, with no port, path or
    /// anything else. A build never names a test coordinator on this device.
    public init(configured text: String) throws(AccountError) {
        guard let url = URL(string: text), url.scheme == "https",
              let host = url.host(percentEncoded: true), !host.isEmpty, !host.contains("%"),
              text == "https://" + host else { throw .invalidOrigin }
        try self.init(url)
    }

    func endpoint(_ path: String) -> URL {
        url.appending(path: path)
    }
}

/// A device's bearer session: 64 lowercase hexadecimal characters. It is
/// never printed, so it can't reach a log by accident.
public struct SessionToken: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    let value: String

    public init(_ value: String) throws(AccountError) {
        guard Self.isValid(value) else { throw .invalidCredential }
        self.value = value
    }

    static func isValid(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public var description: String { "SessionToken(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// One HTTPS exchange with the coordinator. Requests keep no cookies, cache,
/// proxy or stored credentials, follow no redirect and cap every body.
final class CoordinatorTransport: Sendable {
    struct Reply: Sendable {
        let status: Int
        let body: Data
        /// When it was sent, by the sender's clock.
        var date: Date?
    }

    /// A status the caller did not accept, with the server's retry hint.
    struct Refusal: Error, Equatable {
        let status: Int
        let retryAfter: Duration?
        /// The coordinator itself says that a deletion left the account as it
        /// was. No proxy in front of it adds that.
        var keptAccount = false
    }

    private let session: URLSession
    private let maximumBytes: Int

    init(requestTimeout: TimeInterval, resourceTimeout: TimeInterval, maximumBytes: Int, protocols: [AnyClass]) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        if !protocols.isEmpty {
            configuration.protocolClasses = protocols + (configuration.protocolClasses ?? [])
        }
        session = URLSession(configuration: configuration, delegate: StrictDelegate(), delegateQueue: nil)
        self.maximumBytes = maximumBytes
    }

    deinit {
        session.invalidateAndCancel()
    }

    /// One attempt. A status outside `statuses` throws `Refusal`. Only a 200
    /// or 202 carries a body: JSON, uncompressed and capped.
    func send(_ request: URLRequest, token: SessionToken?, accepting statuses: Set<Int>,
              onUnauthorized: @Sendable () -> Void = {}) async throws -> Reply {
        try Task.checkCancellation()
        var request = request
        if let token { request.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.url == request.url
            else { throw AccountError.invalidResponse }
            guard statuses.contains(http.statusCode) else {
                // Only a 401 means this device's session has ended. A 403
                // concerns the operation.
                if http.statusCode == 401 { onUnauthorized() }
                throw Refusal(status: http.statusCode, retryAfter: Self.retryAfter(http),
                              keptAccount: http.value(forHTTPHeaderField: "Daylight-Account") == "kept")
            }
            let date = Self.date(http)
            guard http.statusCode == 200 || http.statusCode == 202
            else { return Reply(status: http.statusCode, body: Data(), date: date) }
            let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
            guard http.mimeType == "application/json", encoding == nil || encoding == "identity"
            else { throw AccountError.invalidResponse }
            guard http.expectedContentLength <= maximumBytes else { throw AccountError.responseTooLarge }
            var body = Data()
            for try await byte in bytes {
                guard body.count < maximumBytes else { throw AccountError.responseTooLarge }
                body.append(byte)
            }
            // A receipt names a request the directory has queued, and only
            // its id withdraws it, so a cancelled task still returns one.
            if http.statusCode != 202 { try Task.checkCancellation() }
            return Reply(status: http.statusCode, body: body, date: date)
        } catch let failure as AccountError {
            throw failure
        } catch let refusal as Refusal {
            throw refusal
        } catch {
            try Task.checkCancellation()
            // Keep only the code: a URL error carries the request it failed.
            throw AccountError.transport((error as? URLError)?.code ?? .unknown)
        }
    }

    /// Reports a refusal by its status alone.
    static func surfaced(_ error: Error) -> Error {
        guard let refusal = error as? Refusal else { return error }
        return AccountError.httpStatus(refusal.status)
    }

    // Only the delay form, bounded to a day. The coordinator never sends a date.
    private static func retryAfter(_ response: HTTPURLResponse) -> Duration? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After"),
              (1...5).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }),
              let seconds = Int(value), seconds <= 86_400 else { return nil }
        return .seconds(seconds)
    }

    // Only the form that every current server sends.
    private static func date(_ response: HTTPURLResponse) -> Date? {
        guard let value = response.value(forHTTPHeaderField: "Date") else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: value)
    }
}

/// Refuses every redirect, so a credential never follows one to another
/// address, and every authentication challenge but the server's own TLS trust.
private final class StrictDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            return (.performDefaultHandling, nil)
        }
        return (.rejectProtectionSpace, nil)
    }
}

/// Exponential steps with equal jitter: each delay falls between half and
/// all of its step.
struct Backoff: Sendable {
    let base: Duration
    let cap: Duration

    func delay(attempt: Int, random: Double) -> Duration {
        let step = min(cap, base * (1 << min(max(attempt - 1, 0), 20)))
        return step / 2 + step / 2 * min(max(random, 0), 1)
    }
}

/// Bounded retries for requests a person is waiting on. Only transport
/// failures, server errors and throttling repeat. Other refusals are final.
struct RetryPolicy: Sendable {
    let attempts: Int
    let backoff: Backoff
    /// Give up instead of waiting longer than this for a `Retry-After` hint.
    let longestHint: Duration

    static let interactive = RetryPolicy(attempts: 3, backoff: Backoff(base: .milliseconds(250), cap: .seconds(2)),
                                         longestHint: .seconds(5))

    func delay(after error: Error, attempt: Int, random: Double) -> Duration? {
        let hint: Duration?
        switch error {
        case let refusal as CoordinatorTransport.Refusal:
            guard refusal.status == 429 || (500...599).contains(refusal.status) else { return nil }
            hint = refusal.retryAfter
        case AccountError.transport(let code):
            guard !Self.permanent.contains(code) else { return nil }
            hint = nil
        default:
            return nil
        }
        let delay = backoff.delay(attempt: attempt, random: random)
        guard let hint else { return delay }
        return hint <= longestHint ? max(delay, hint) : nil
    }

    // Repeating these cannot succeed, and trust failures must stay visible.
    private static let permanent: Set<URLError.Code> = [
        .cancelled, .badURL, .unsupportedURL, .userCancelledAuthentication, .userAuthenticationRequired,
        .appTransportSecurityRequiresSecureConnection, .serverCertificateHasBadDate,
        .serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
        .clientCertificateRejected, .clientCertificateRequired, .httpTooManyRedirects,
        .redirectToNonExistentLocation, .dataLengthExceedsMaximum,
    ]
}

/// Repeats a request that a person is waiting on, as its policy allows.
struct Retries: Sendable {
    var policy = RetryPolicy.interactive
    /// Tests supply a clock. Neither this nor `random` changes any check.
    var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var random: @Sendable () -> Double = { Double.random(in: 0...1) }

    /// Runs `request` until it succeeds or repeating it can't help.
    func run<Value>(_ request: () async throws -> Value) async throws -> Value {
        var attempt = 1
        while true {
            do {
                return try await request()
            } catch {
                guard attempt < policy.attempts,
                      let delay = policy.delay(after: error, attempt: attempt, random: random())
                else { throw CoordinatorTransport.surfaced(error) }
                try await pause(delay)
                attempt += 1
            }
        }
    }
}

/// Gives one exchange's outcome to its caller or, if the caller was cancelled
/// first, back to the exchange to undo. One lock decides which, so an outcome
/// is either returned or undone, never both and never neither.
final class Handoff<Value: Sendable>: Sendable {
    private enum State: Sendable {
        /// No outcome yet. Holds the caller once it waits.
        case pending(CheckedContinuation<Value, Error>?)
        /// The outcome came before the caller waited. It is the caller's.
        case ready(Result<Value, Error>)
        /// The caller was cancelled first.
        case abandoned
        case settled
    }

    private let state = OSAllocatedUnfairLock(initialState: State.pending(nil))

    /// Runs `exchange` apart from its caller. Cancelling a request doesn't
    /// unsend it, and would lose what the coordinator may have made for it.
    /// So a cancelled caller returns at once, and `undo` gets what the
    /// exchange still brings.
    static func run(_ exchange: @escaping @Sendable () async throws -> Value,
                    undo: @escaping @Sendable (Value) async -> Void) async throws -> Value {
        try Task.checkCancellation()
        let handoff = Handoff()
        Task {
            let outcome: Result<Value, Error>
            do { outcome = .success(try await exchange()) } catch { outcome = .failure(error) }
            if handoff.deliver(outcome), case .success(let value) = outcome { await undo(value) }
        }
        return try await withTaskCancellationHandler {
            try await handoff.value()
        } onCancel: {
            handoff.abandon()
        }
    }

    /// The caller waits here once.
    func value() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let outcome: Result<Value, Error>? = state.withLock { state in
                switch state {
                case .pending:
                    state = .pending(continuation)
                    return nil
                case .ready(let outcome):
                    state = .settled
                    return outcome
                case .abandoned, .settled:
                    return .failure(CancellationError())
                }
            }
            if let outcome { continuation.resume(with: outcome) }
        }
    }

    func abandon() {
        let waiting: CheckedContinuation<Value, Error>? = state.withLock { state in
            guard case .pending(let waiting) = state else { return nil }
            state = .abandoned
            return waiting
        }
        waiting?.resume(throwing: CancellationError())
    }

    /// The exchange's outcome, delivered once. True if the caller had already
    /// gone, so the exchange must undo a success itself.
    func deliver(_ outcome: Result<Value, Error>) -> Bool {
        let (abandoned, waiting): (Bool, CheckedContinuation<Value, Error>?) = state.withLock { state in
            switch state {
            case .pending(nil):
                state = .ready(outcome)
                return (false, nil)
            case .pending(let waiting?):
                state = .settled
                return (false, waiting)
            case .abandoned:
                state = .settled
                return (true, nil)
            case .ready, .settled:
                return (false, nil)
            }
        }
        waiting?.resume(with: outcome)
        return abandoned
    }
}
