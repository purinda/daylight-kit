import Foundation

/// Checks and ends this device's account session. Signing in is separate:
/// it needs the coordinator's native Sign in with Apple route.
public final class AccountSessionClient: Sendable {
    static let maximumBytes = 8 * 1024
    private let sessionURL: URL
    private let transport: CoordinatorTransport

    public convenience init(origin: CoordinatorOrigin) {
        self.init(origin: origin, protocols: [])
    }

    /// Tests supply URL protocols. They change neither the origin nor any check.
    init(origin: CoordinatorOrigin, protocols: [AnyClass]) {
        sessionURL = origin.endpoint("v1/auth/session")
        transport = CoordinatorTransport(requestTimeout: 10, resourceTimeout: 20, maximumBytes: Self.maximumBytes,
                                         protocols: protocols)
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
    /// ended already.
    public func signOut(_ token: SessionToken) async throws {
        var request = URLRequest(url: sessionURL)
        request.httpMethod = "DELETE"
        do {
            _ = try await transport.send(request, token: token, accepting: [204, 401])
        } catch {
            throw CoordinatorTransport.surfaced(error)
        }
    }

    private struct Current: Decodable {
        let expiresAt: Int64
        private enum CodingKeys: String, CodingKey { case expiresAt = "expires_at" }
    }
}
