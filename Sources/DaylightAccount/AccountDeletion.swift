import Foundation

/// What became of an account whose deletion was sent.
public enum AccountDeletion: Equatable, Sendable {
    /// The account is gone, on every device, and this device has forgotten
    /// its session.
    case deleted
    /// The deletion didn't happen, and won't any more. This device is still
    /// signed in.
    case stillThere
    /// The coordinator can't be reached, so the account may be gone. This
    /// device remembers that, even after a restart, until
    /// ``DeviceAccount/checkDeletion(of:)`` finds out or the session is
    /// forgotten.
    case unconfirmed
    /// The session has expired in the meantime, so it can't tell any more
    /// whether the account is gone. This device keeps the expired session.
    case sessionExpired
}

/// The two clocks a deletion needs. Tests supply their own.
struct DeviceClock: Sendable {
    /// The time of day, which the person or the network can move.
    var now: @Sendable () -> Date = { Date() }
    /// Time that only goes forwards, also while this device sleeps. It means
    /// nothing after the app is closed.
    var steady: @Sendable () -> Duration = { [start = ContinuousClock.now] in ContinuousClock.now - start }
    var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
}

/// Deleting the account for every device. The coordinator goes on with a
/// deletion that it has started, even if this device is no longer there to
/// hear the answer. The session then tells: the coordinator stops accepting
/// it when its account goes.
extension DeviceAccount {
    /// Every deletion has finished or failed by now, counted from when it was
    /// sent: the coordinator needs about 55 seconds at worst.
    static let longestDeletion: Duration = .seconds(75)
    /// Between two checks of the session. The coordinator's proxy allows
    /// thirty requests a minute.
    static let betweenChecks: Duration = .seconds(5)
    /// A session refused this close to its end may just have expired.
    static let expiryMargin: TimeInterval = 60

    /// Deletes the account that `session` is signed in to, once the person has
    /// confirmed it on Apple's sheet. For that, show the sheet with a new
    /// ``nonce()``. The confirmation works once, so nothing is sent twice.
    ///
    /// When the answer is lost, this checks the session until 75 seconds
    /// after the deletion was sent. Until the result is known, this device
    /// remembers that the deletion is unconfirmed, from before it is sent.
    ///
    /// Throws when this deleted nothing, and then nothing is left to confirm:
    /// - ``AccountError/signInRefused`` and
    ///   ``AccountError/differentAppleAccount``, for the confirmation;
    /// - ``AccountError/notSignedIn`` if the session has ended, as when the
    ///   account is gone already. This device then forgets the session;
    /// - ``AccountError/keychain(_:)`` if this device can't remember the
    ///   deletion, so it isn't sent;
    /// - another ``AccountError`` if it couldn't be sent, or was refused.
    ///
    /// Cancelling the task can't stop a deletion that was sent. It stops the
    /// checks, and then ``checkDeletion(of:)`` can go on with them. Signing
    /// out stops them for good. Both throw `CancellationError`.
    public func deleteAccount(of session: AccountSession,
                              confirmedBy apple: AppleSignIn) async throws -> AccountDeletion {
        guard session.origin == origin else { throw AccountError.invalidOrigin }
        try Task.checkCancellation()
        let sent = clock.steady()
        guard try vault.noteDeletion(of: session, sentAt: clock.now()) else { throw AccountError.notSignedIn }
        let answer = await Task { [client] in await client.deleteAccount(of: session, confirmedBy: apple) }.value
        // Once the answer is known, a Keychain that refuses can't change it.
        // It leaves the note, so that the next check finds the same again.
        switch answer {
        case .deleted:
            try? vault.remove(session)
            return .deleted
        case .refused(.notSignedIn):
            try? vault.remove(session)
            throw AccountError.notSignedIn
        case .refused(let reason):
            dropNote(of: session)
            throw reason
        case .unclear:
            guard let found = try await settle(session, by: sent + Self.longestDeletion)
            else { throw CancellationError() }
            return found
        }
    }

    /// Whether nobody knows yet what became of a deletion of `session`'s
    /// account. Reads only the Keychain, so it can tell as the app starts.
    public func hasUnconfirmedDeletion(of session: AccountSession) throws -> Bool {
        guard session.origin == origin else { throw AccountError.invalidOrigin }
        return try vault.unconfirmedDeletion(of: session) != nil
    }

    /// Finds out what became of an unconfirmed deletion, by checking the
    /// session until 75 seconds after the deletion was sent, or once if that
    /// is past. Nil if there is none to find out about, or the person signed
    /// out meanwhile. Cancelling the task changes nothing.
    ///
    /// Only the time of day tells how long ago the deletion was sent. If this
    /// device's clock was moved back since, the 75 seconds start again. If it
    /// was moved forwards, they end early. Whether a refused session had
    /// expired goes by the coordinator's clock, which decides that, so an
    /// expired session isn't taken for a deleted account when this device's
    /// clock is wrong.
    public func checkDeletion(of session: AccountSession) async throws -> AccountDeletion? {
        guard session.origin == origin else { throw AccountError.invalidOrigin }
        guard let sentAt = try vault.unconfirmedDeletion(of: session) else { return nil }
        let passed = Duration.seconds(clock.now().timeIntervalSince(sentAt))
        let left = passed < .zero ? Self.longestDeletion : max(.zero, Self.longestDeletion - passed)
        return try await settle(session, by: clock.steady() + left)
    }

    /// Checks the session until it has ended, or a check that begins at `end`
    /// or later. Nil if the deletion is no longer unconfirmed, as when the
    /// person has signed out, which ends the session too.
    private func settle(_ session: AccountSession, by end: Duration) async throws -> AccountDeletion? {
        while true {
            let last = clock.steady() >= end
            let standing = try await standing(of: session, last: last)
            guard try vault.unconfirmedDeletion(of: session) != nil else { return nil }
            switch standing {
            case .refused(let date) where (date ?? clock.now()) < session.expiresAt - Self.expiryMargin:
                try? vault.remove(session)
                return .deleted
            case .refused:
                dropNote(of: session)
                return .sessionExpired
            case .accepted where last:
                dropNote(of: session)
                return .stillThere
            case nil where last && session.hasExpired(at: clock.now()):
                dropNote(of: session)
                return .sessionExpired
            case nil where last:
                return .unconfirmed
            case .accepted, nil:
                try await clock.pause(max(.zero, min(Self.betweenChecks, end - clock.steady())))
            }
        }
    }

    /// Nil if the coordinator didn't say.
    private func standing(of session: AccountSession, last: Bool) async throws -> AccountSessionClient.Standing? {
        do {
            return try await last ? client.standing(of: session) : client.standingAskedOnce(of: session)
        } catch let cancelled as CancellationError {
            throw cancelled
        } catch {
            return nil
        }
    }

    private func dropNote(of session: AccountSession) {
        _ = try? vault.noteDeletion(of: session, sentAt: nil)
    }
}
