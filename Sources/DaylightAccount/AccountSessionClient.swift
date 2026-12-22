import Foundation

/// The coordinator's account routes: starts, checks and ends this device's
/// session. Only ending one is tried again if it fails.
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
        var request = URLRequest(url: origin.endpoint("v1/auth/apple/native/exchange"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["nonce": apple.nonce.value, "code": apple.code])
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

    /// When the session expires while the coordinator accepts it, or nil
    /// once the coordinator refuses it.
    public func expiry(of token: SessionToken) async throws -> Date? {
        do {
            let reply = try await transport.send(URLRequest(url: sessionURL), token: token, accepting: [200, 401])
            guard reply.status == 200 else { return nil }
            guard let current = try? JSONDecoder().decode(Current.self, from: reply.body), current.expiresAt > 0
            else { throw AccountError.invalidResponse }
            return Date(timeIntervalSince1970: TimeInterval(current.expiresAt))
        } catch {
            throw CoordinatorTransport.surfaced(error)
        }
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
