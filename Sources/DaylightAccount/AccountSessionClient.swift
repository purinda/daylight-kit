import Foundation

/// The coordinator's account routes: starts, checks and ends this device's
/// session, and deletes its account. What spends a code from Apple's sheet
/// is sent only once.
public final class AccountSessionClient: Sendable {
    static let maximumBytes = 8 * 1024
    /// For a request that makes the coordinator ask Apple, which it may do
    /// twice, each time waiting for its turn and then for the answer.
    static let patience: TimeInterval = 60

    private let origin: CoordinatorOrigin
    private let sessionURL: URL
    private let transport: CoordinatorTransport
    private let patientTransport: CoordinatorTransport
    private let retries: Retries

    public convenience init(origin: CoordinatorOrigin) {
        self.init(origin: origin, protocols: [], retries: Retries())
    }

    /// Tests supply URL protocols and a clock. They change neither the origin
    /// nor any check.
    init(origin: CoordinatorOrigin, protocols: [AnyClass], retries: Retries) {
        self.origin = origin
        self.retries = retries
        sessionURL = origin.endpoint("v1/auth/session")
        transport = CoordinatorTransport(requestTimeout: 10, resourceTimeout: 20, maximumBytes: Self.maximumBytes,
                                         protocols: protocols)
        patientTransport = CoordinatorTransport(requestTimeout: Self.patience, resourceTimeout: Self.patience,
                                                maximumBytes: Self.maximumBytes, protocols: protocols)
    }

    /// A nonce for showing Apple's sheet once, to sign in or to confirm
    /// deleting the account.
    func nonce() async throws -> SignInNonce {
        var request = URLRequest(url: origin.endpoint("v1/auth/apple/native/start"))
        request.httpMethod = "POST"
        do {
            let reply = try await transport.send(request, token: nil, accepting: [200])
            guard let started = try? JSONDecoder().decode(Started.self, from: reply.body)
            else { throw AccountError.invalidResponse }
            return try SignInNonce(started.nonce)
        } catch {
            throw CoordinatorTransport.surfaced(error)
        }
    }

    /// Redeems what Apple's sheet gave back for a new session. That spends
    /// it whatever the outcome, so it can't be tried again.
    func signIn(with apple: AppleSignIn) async throws -> AccountSession {
        let request = try Self.request(origin.endpoint("v1/auth/apple/native/exchange"), redeeming: apple)
        do {
            let reply = try await patientTransport.send(request, token: nil, accepting: [200])
            guard let issued = try? JSONDecoder().decode(Issued.self, from: reply.body), issued.expiresAt > 0,
                  let token = try? SessionToken(issued.token) else { throw AccountError.invalidResponse }
            return AccountSession(origin: origin, token: token,
                                  expiresAt: Date(timeIntervalSince1970: TimeInterval(issued.expiresAt)))
        } catch let refusal as CoordinatorTransport.Refusal where refusal.status == 400 {
            throw AccountError.signInRefused
        } catch {
            throw CoordinatorTransport.surfaced(error)
        }
    }

    /// What the coordinator says about a session.
    enum Standing: Equatable, Sendable {
        case accepted
        /// Refused, at this time by the coordinator's own clock if it told.
        case refused(Date?)
    }

    /// Whether the coordinator accepts `session`, asked again a few times if
    /// it can't be reached.
    func standing(of session: AccountSession) async throws -> Standing {
        try await retries.run { try await standingAskedOnce(of: session) }
    }

    /// For a caller that asks again itself.
    func standingAskedOnce(of session: AccountSession) async throws -> Standing {
        let reply = try await transport.send(URLRequest(url: sessionURL), token: session.token, accepting: [200, 401])
        guard reply.status == 200 else { return .refused(reply.date) }
        // A session's end never moves, so this would be another session's.
        guard let current = try? JSONDecoder().decode(Current.self, from: reply.body),
              TimeInterval(current.expiresAt) == session.expiresAt.timeIntervalSince1970
        else { throw AccountError.invalidResponse }
        return .accepted
    }

    /// What is known once a deletion has been sent.
    enum DeletionAnswer: Equatable, Sendable {
        /// The account is gone, with every session on it.
        case deleted
        /// Nothing was deleted by this request, for this reason.
        case refused(AccountError)
        /// The account may be gone, or may still be about to go.
        case unclear
    }

    /// Asks once to delete the account that `session` is signed in to, as
    /// `apple` confirms. That spends `apple` whatever the outcome.
    func deleteAccount(of session: AccountSession, confirmedBy apple: AppleSignIn) async -> DeletionAnswer {
        do {
            let request = try Self.request(origin.endpoint("v1/auth/account/delete"), redeeming: apple)
            _ = try await patientTransport.send(request, token: session.token, accepting: [204])
            return .deleted
        } catch let refusal as CoordinatorTransport.Refusal {
            switch refusal.status {
            case 400: return .refused(.signInRefused)
            case 401: return .refused(.notSignedIn)
            case 403: return .refused(.differentAppleAccount)
            // Refused by the coordinator before it deletes anything, or by a
            // proxy that didn't pass it on, as when there are too many.
            case 402..<500: return .refused(.httpStatus(refusal.status))
            // A proxy says 502 or 504 when it loses the coordinator or stops
            // waiting for it, and the deletion goes on. The coordinator's own
            // 503 means that the account is still there, but a gateway in
            // front of it can answer 503 too, and nothing tells them apart.
            default: return .unclear
            }
        } catch AccountError.transport(let code) where Self.neverSent.contains(code) {
            return .refused(.transport(code))
        } catch {
            return .unclear
        }
    }

    /// Failures from before there is a connection to send anything on.
    private static let neverSent: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .dataNotAllowed,
        .internationalRoamingOff, .callIsActive, .appTransportSecurityRequiresSecureConnection,
        .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid,
    ]

    /// A request that spends what Apple's sheet gave back.
    private static func request(_ url: URL, redeeming apple: AppleSignIn) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["nonce": apple.nonce.value, "code": apple.code])
        return request
    }

    /// Ends the session. A session the coordinator no longer accepts has
    /// ended already, so trying again after a lost answer does no harm.
    public func signOut(_ token: SessionToken) async throws {
        var request = URLRequest(url: sessionURL)
        request.httpMethod = "DELETE"
        _ = try await retries.run { try await transport.send(request, token: token, accepting: [204, 401]) }
    }

    private struct Started: Decodable { let nonce: String }

    private struct Issued: Decodable {
        let token: String
        let expiresAt: Int64
        private enum CodingKeys: String, CodingKey { case token, expiresAt = "expires_at" }
    }

    private struct Current: Decodable {
        let expiresAt: Int64
        private enum CodingKeys: String, CodingKey { case expiresAt = "expires_at" }
    }
}
