import Foundation

/// This device's optional sign-in to the person's account, which finds
/// their Macs over the internet. Signing in grants nothing by itself: each
/// Mac still asks for its own pairing, and connections on the local network
/// need no account.
///
/// Apple is the only way to sign in, and the app shows Apple's sheet. This
/// device keeps only the coordinator's session token and when it expires.
///
/// Every failure is an ``AccountError``, except that a cancelled task gets
/// a `CancellationError`.
public final class DeviceAccount: Sendable {
    /// Sessions last 30 days at most. A day more allows for this device's
    /// clock.
    static let longestSession: TimeInterval = 31 * 24 * 60 * 60

    private let origin: CoordinatorOrigin
    private let client: AccountSessionClient
    private let vault: SessionVault
    private let now: @Sendable () -> Date

    /// The account at `origin`. Its session is kept in this device's
    /// Keychain under `service`, a name of the app's own.
    public convenience init(origin: CoordinatorOrigin, service: String) {
        self.init(origin: origin, client: AccountSessionClient(origin: origin),
                  vault: SessionVault(origin: origin, service: service), now: { Date() })
    }

    /// Tests supply a stand-in coordinator, a Keychain in memory and a clock.
    init(origin: CoordinatorOrigin, client: AccountSessionClient, vault: SessionVault,
         now: @escaping @Sendable () -> Date) {
        self.origin = origin
        self.client = client
        self.vault = vault
        self.now = now
    }

    /// The session this device keeps, or nil if it is signed out. The
    /// session may have expired, or ended at the coordinator. Reads only the
    /// Keychain. If that refuses, this throws ``AccountError/keychain(_:)``,
    /// which doesn't mean that this device is signed out.
    public func session() throws -> AccountSession? {
        try vault.session()
    }

    /// Whether the coordinator still accepts `session`. Throws if it can't
    /// be asked, as when this device is offline. Nothing changes here.
    public func accepts(_ session: AccountSession) async throws -> Bool {
        guard session.origin == origin else { throw AccountError.invalidOrigin }
        guard !session.hasExpired(at: now()), let expiry = try await client.expiry(of: session.token)
        else { return false }
        // A session's end never moves, so this would be another session's.
        guard expiry == session.expiresAt else { throw AccountError.invalidResponse }
        return true
    }

    /// Asks for a nonce, for showing Apple's sheet once.
    public func nonce() async throws -> SignInNonce {
        try await client.nonce()
    }

    /// Signs in with what Apple's sheet gave back, and keeps the session in
    /// place of any earlier one, which ends. This may take a minute, as the
    /// coordinator asks Apple. What the sheet gave back works once, so after
    /// a failure start again with a new nonce.
    ///
    /// A session that is made but not kept, because the task was cancelled
    /// or the Keychain refused, is ended at the coordinator.
    public func signIn(with apple: AppleSignIn) async throws -> AccountSession {
        let made = try await Handoff.run { [client] in
            try await client.signIn(with: apple)
        } undo: { [client] made in
            try? await client.signOut(made.token)
        }
        let replaced: AccountSession?
        do {
            let lasts = made.expiresAt.timeIntervalSince(now())
            guard lasts > 0, lasts <= Self.longestSession else { throw AccountError.invalidResponse }
            try Task.checkCancellation()
            replaced = try vault.replace(with: made)
        } catch {
            discard(made)
            throw error
        }
        if let replaced, replaced.token != made.token, !replaced.hasExpired(at: now()) { discard(replaced) }
        return made
    }

    /// Forgets `session` on this device, even offline, then asks the
    /// coordinator to end it. Cancelling the task doesn't stop either.
    ///
    /// Throws ``AccountError/signOutNotConfirmed`` if the coordinator didn't
    /// confirm it: this device is signed out all the same. Only
    /// ``AccountError/keychain(_:)`` means that this device still keeps the
    /// session, and the coordinator has been asked to end it even then.
    public func signOut(_ session: AccountSession) async throws {
        guard session.origin == origin else { throw AccountError.invalidOrigin }
        let forgotten = Result { try vault.remove(session) }
        var confirmed = true
        // One that has expired has ended at the coordinator already.
        if !session.hasExpired(at: now()) {
            confirmed = await Task { [client] in (try? await client.signOut(session.token)) != nil }.value
        }
        try forgotten.get()
        guard confirmed else { throw AccountError.signOutNotConfirmed }
    }

    /// Forgets `session` on this device only, once the coordinator no longer
    /// accepts it. A session kept since then stays.
    public func forget(_ session: AccountSession) throws {
        guard session.origin == origin else { throw AccountError.invalidOrigin }
        try vault.remove(session)
    }

    /// Ends a session that nobody holds any more, if the coordinator can be
    /// reached. Nobody waits for it.
    private func discard(_ session: AccountSession) {
        Task(priority: .utility) { [client] in try? await client.signOut(session.token) }
    }
}
