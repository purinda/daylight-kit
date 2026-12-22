import Foundation

/// This device's session on the person's account, from signing in with
/// Apple. It finds the account's Macs over the internet and nothing more:
/// each Mac still asks for its own pairing.
public struct AccountSession: Equatable, Sendable {
    /// The coordinator that made the session. Its token goes nowhere else.
    public let origin: CoordinatorOrigin
    public let token: SessionToken
    /// When the coordinator stops accepting the session, however it is
    /// used: 30 days after signing in.
    public let expiresAt: Date

    public func hasExpired(at now: Date = Date()) -> Bool { expiresAt <= now }
}
