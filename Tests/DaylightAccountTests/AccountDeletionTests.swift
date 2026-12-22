import Foundation
import os
import Security
import Testing
@testable import DaylightAccount

/// Deleting the account, and finding out later whether it worked. The clock
/// moves only by the pauses between checks, or as a test moves it.
extension DeviceAccountTests {
    /// The coordinator's reply while it accepts `session`.
    private func accepted(_ session: AccountSession) -> StubCoordinator.Reply {
        .json(200, #"{"expires_at":\#(Int(session.expiresAt.timeIntervalSince1970))}"#)
    }

    /// Its refusal of a session, at a time by its own clock.
    private func refused(at date: Date) -> StubCoordinator.Reply {
        let text = DateFormatter()
        text.locale = Locale(identifier: "en_US_POSIX")
        text.timeZone = .gmt
        text.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return .empty(401, headers: ["Date": text.string(from: date)])
    }

    private static let offline = StubCoordinator.Reply.failing(.notConnectedToInternet)

    /// A session that this device keeps, at a coordinator that answers with
    /// `fallback` once its replies run out.
    private func signedIn(fallback: StubCoordinator.Reply = .empty(500)) throws
        -> (stub: StubCoordinator, kept: AccountSession, account: DeviceAccount) {
        let stub = try StubCoordinator([], fallback: fallback)
        let kept = try session(stub, "a1")
        _ = try vault(stub.origin).replace(with: kept)
        return (stub, kept, account(stub))
    }

    /// The same, with a deletion that was sent just now and never answered.
    private func unconfirmed(fallback: StubCoordinator.Reply = .empty(500)) throws
        -> (stub: StubCoordinator, kept: AccountSession, account: DeviceAccount) {
        let made = try signedIn(fallback: fallback)
        #expect(try vault(made.stub.origin).noteDeletion(of: made.kept, sentAt: clock.now))
        return made
    }

    // MARK: Answered

    @Test func deletesTheAccountAndForgetsTheSession() async throws {
        let (stub, kept, account) = try signedIn()
        let noted = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        stub.reply(with: [.empty(204).whenItArrives {
            // The app may close while it waits, so this is kept already.
            let remembered = try? account.hasUnconfirmedDeletion(of: kept)
            noted.withLock { $0 = remembered }
        }])
        #expect(try await account.deleteAccount(of: kept, confirmedBy: apple()) == .deleted)
        #expect(noted.withLock { $0 } == true)
        #expect(said(stub.requests) == ["POST delete a1"])
        #expect(try account.session() == nil && keychain.items.isEmpty && clock.pauses.isEmpty)
    }

    @Test func aRefusedDeletionLeavesNothingToConfirm() async throws {
        let answers: [(StubCoordinator.Reply, AccountError)] = [
            (.empty(400), .signInRefused), (.empty(403), .differentAppleAccount), (.empty(429), .httpStatus(429)),
            (.empty(503, headers: ["Daylight-Account": "kept"]), .httpStatus(503)),
            (Self.offline, .transport(.notConnectedToInternet)),
        ]
        let (stub, kept, account) = try signedIn()
        let before = keychain.items
        for (reply, error) in answers {
            stub.reply(with: [reply])
            await #expect(throws: error) { try await account.deleteAccount(of: kept, confirmedBy: apple()) }
            #expect(try account.session() == kept && !account.hasUnconfirmedDeletion(of: kept))
        }
        #expect(said(stub.requests) == Array(repeating: "POST delete a1", count: answers.count))
        #expect(keychain.items == before && clock.pauses.isEmpty)
    }

    @Test func forgetsASessionThatHadEndedBeforeTheDeletion() async throws {
        let (stub, kept, account) = try signedIn()
        stub.reply(with: [.empty(401)])
        await #expect(throws: AccountError.notSignedIn) {
            try await account.deleteAccount(of: kept, confirmedBy: apple())
        }
        #expect(stub.requests.count == 1 && keychain.items.isEmpty)
    }

    @Test func sendsNoDeletionThatItCouldNotRemember() async throws {
        let (stub, kept, account) = try signedIn()
        keychain.refuse(.update, with: errSecNotAvailable)
        await #expect(throws: AccountError.keychain(errSecNotAvailable)) {
            try await account.deleteAccount(of: kept, confirmedBy: apple())
        }
        keychain.refuse(.update, with: nil)
        try account.forget(kept)
        await #expect(throws: AccountError.notSignedIn) {
            try await account.deleteAccount(of: kept, confirmedBy: apple())
        }
        #expect(stub.requests.isEmpty)
    }

    /// The answer stands. The note stays too, so the next check says it again.
    @Test func saysWhatHappenedEvenIfTheKeychainThenRefuses() async throws {
        let (stub, kept, account) = try signedIn()
        stub.reply(with: [.empty(204), refused(at: Self.start)])
        keychain.refuse(.delete, with: errSecNotAvailable)
        #expect(try await account.deleteAccount(of: kept, confirmedBy: apple()) == .deleted)
        #expect(try account.hasUnconfirmedDeletion(of: kept))
        keychain.refuse(.delete, with: nil)
        #expect(try await self.account(stub).checkDeletion(of: kept) == .deleted)
        #expect(keychain.items.isEmpty)
    }

    // MARK: Not answered

    @Test func findsOutThatAnUnansweredDeletionWorked() async throws {
        for lost in [.failing(.networkConnectionLost), .failing(.timedOut), .empty(502), .empty(503),
                     .empty(504)] as [StubCoordinator.Reply] {
            let (stub, kept, account) = try signedIn()
            // The coordinator goes on with it, and can't always be reached.
            stub.reply(with: [lost, accepted(kept), Self.offline, accepted(kept), refused(at: Self.start)])
            #expect(try await account.deleteAccount(of: kept, confirmedBy: apple()) == .deleted)
            #expect(said(stub.requests) == ["POST delete a1"] + Array(repeating: "GET session a1", count: 4))
            #expect(keychain.items.isEmpty)
        }
        #expect(clock.pauses == Array(repeating: .seconds(5), count: 15))
    }

    /// Only a check at 75 seconds or later says that it didn't work.
    @Test func findsOutThatAnUnansweredDeletionDidNotWork() async throws {
        let (stub, kept, account) = try signedIn()
        let accepted = accepted(kept), checks = OSAllocatedUnfairLock(initialState: [Date]())
        stub.reply(with: [.empty(504).whenItArrives { [clock] in clock.pass(.seconds(32)) }])
        stub.reply(with: Array(repeating: accepted.whenItArrives { [clock] in
            checks.withLock { $0.append(clock.now) }
        }, count: 20))
        #expect(try await account.deleteAccount(of: kept, confirmedBy: apple()) == .stillThere)
        #expect(checks.withLock { $0 }.map { Int($0.timeIntervalSince(Self.start)) }
                == [32, 37, 42, 47, 52, 57, 62, 67, 72, 75])
        #expect(try account.session() == kept && !account.hasUnconfirmedDeletion(of: kept))
    }

    @Test func remembersADeletionThatItCannotConfirm() async throws {
        let (stub, kept, account) = try signedIn(fallback: Self.offline)
        stub.reply(with: [.failing(.networkConnectionLost), accepted(kept)])
        #expect(try await account.deleteAccount(of: kept, confirmedBy: apple()) == .unconfirmed)
        #expect(clock.pauses.reduce(.zero, +) == .seconds(75))

        // Days later, after a restart, one check at a time is enough.
        clock.pass(.seconds(5 * Self.day))
        let restarted = self.account(stub), pauses = clock.pauses.count
        #expect(try restarted.session() == kept && restarted.hasUnconfirmedDeletion(of: kept))
        #expect(try await restarted.checkDeletion(of: kept) == .unconfirmed)
        #expect(try restarted.hasUnconfirmedDeletion(of: kept))
        stub.reply(with: [refused(at: clock.now)])
        #expect(try await restarted.checkDeletion(of: kept) == .deleted)
        #expect(keychain.items.isEmpty && clock.pauses.count == pauses)
    }

    @Test func aLaterCheckSaysThatTheAccountIsStillThere() async throws {
        let (stub, kept, account) = try unconfirmed()
        clock.pass(.seconds(75))
        // The first answers are lost, as when the network is just back.
        stub.reply(with: [.failing(.networkConnectionLost), .empty(502), accepted(kept)])
        #expect(try await account.checkDeletion(of: kept) == .stillThere)
        #expect(try account.session() == kept && !account.hasUnconfirmedDeletion(of: kept))
        // That settled it.
        #expect(try await account.checkDeletion(of: kept) == nil)
        #expect(stub.requests.count == 3 && clock.pauses.isEmpty)
    }

    /// The app was closed and opened again while the deletion went on.
    @Test func aCheckSoonAfterWaitsForTheRestOfTheTime() async throws {
        let (_, kept, account) = try unconfirmed(fallback: Self.offline)
        clock.pass(.seconds(33))
        #expect(try await account.checkDeletion(of: kept) == .unconfirmed)
        #expect(clock.pauses == Array(repeating: .seconds(5), count: 8) + [.seconds(2)])
    }

    // MARK: Clocks and expiry

    @Test func waitsTheWholeTimeAgainIfTheClockWasMovedBack() async throws {
        let (stub, kept, account) = try unconfirmed()
        stub.reply(with: Array(repeating: accepted(kept), count: 16))
        clock.pass(.seconds(60))
        clock.move(by: -Self.day)
        #expect(try await account.checkDeletion(of: kept) == .stillThere)
        #expect(clock.pauses.reduce(.zero, +) == .seconds(75) && stub.requests.count == 16)
    }

    /// Moving it while a check runs changes nothing.
    @Test func countsTheTimeWithAClockThatNobodyMoves() async throws {
        let (stub, kept, account) = try signedIn()
        stub.reply(with: [.empty(504)] + Array(repeating: accepted(kept), count: 16))
        let day = OSAllocatedUnfairLock(initialState: Self.day)
        clock.beforeEachPause { [clock] in
            clock.move(by: day.withLock { $0 = -$0; return $0 })
        }
        #expect(try await account.deleteAccount(of: kept, confirmedBy: apple()) == .stillThere)
        #expect(clock.pauses.reduce(.zero, +) == .seconds(75))
    }

    /// Once a session may have expired, its refusal says nothing about the
    /// account. The coordinator's clock decides, however wrong this device's.
    @Test(arguments: [-40, 0, 40]) func goesByTheCoordinatorsClockForExpiry(_ wrongBy: Double) async throws {
        for (left, outcome) in [(-1, .sessionExpired), (0, .sessionExpired), (60, .sessionExpired), (61, .deleted),
                                (Self.day, .deleted)] as [(TimeInterval, AccountDeletion)] {
            let (stub, kept, account) = try unconfirmed()
            clock.pass(.seconds(75))
            clock.move(by: wrongBy * Self.day)
            stub.reply(with: Array(repeating: refused(at: kept.expiresAt - left), count: 1))
            #expect(try await account.checkDeletion(of: kept) == outcome)
            // An expired session stays, for the app to say so.
            #expect(try account.session() == (outcome == .deleted ? nil : kept))
            #expect(try !account.hasUnconfirmedDeletion(of: kept) && stub.requests.count == 1)
            clock.move(by: -wrongBy * Self.day)
        }
    }

    @Test func goesByItsOwnClockIfTheCoordinatorDoesNotTell() async throws {
        let (stub, kept, account) = try unconfirmed(fallback: .empty(401))
        clock.pass(.seconds(30 * Self.day - 60))
        #expect(try await account.checkDeletion(of: kept) == .sessionExpired)
        #expect(try account.session() == kept && vault(stub.origin).noteDeletion(of: kept, sentAt: Self.start))
        clock.move(by: -1)
        #expect(try await account.checkDeletion(of: kept) == .deleted)
    }

    @Test func stopsAskingOnceTheSessionHasExpired() async throws {
        let (_, kept, account) = try unconfirmed(fallback: Self.offline)
        clock.pass(.seconds(30 * Self.day - 1))
        #expect(try await account.checkDeletion(of: kept) == .unconfirmed)
        clock.pass(.seconds(1))
        #expect(try await account.checkDeletion(of: kept) == .sessionExpired)
        #expect(try account.session() == kept && !account.hasUnconfirmedDeletion(of: kept))
    }

    // MARK: Signing out and cancelling

    /// Signing out ends the session too, which must not pass for a deletion.
    @Test func signingOutEndsTheChecks() async throws {
        let (stub, kept, account) = try unconfirmed(fallback: refused(at: Self.start))
        stub.reply(with: [refused(at: Self.start).whenItArrives { [self] in try? vault(stub.origin).remove(kept) }])
        #expect(try await account.checkDeletion(of: kept) == nil)
        #expect(try await account.checkDeletion(of: kept) == nil)
        #expect(stub.requests.count == 1)

        _ = try vault(stub.origin).replace(with: kept)
        stub.reply(with: [.empty(504).whenItArrives { [self] in try? vault(stub.origin).remove(kept) }])
        await #expect(throws: CancellationError.self) {
            try await account.deleteAccount(of: kept, confirmedBy: apple())
        }
        #expect(keychain.items.isEmpty)
    }

    @Test func signingOutForgetsAnUnconfirmedDeletion() async throws {
        let (stub, kept, account) = try unconfirmed()
        stub.reply(with: [.empty(204)])
        try await account.signOut(kept)
        #expect(try !account.hasUnconfirmedDeletion(of: kept) && keychain.items.isEmpty)
        #expect(try await account.checkDeletion(of: kept) == nil)
        #expect(said(stub.requests) == ["DELETE session a1"])
    }

    @Test func cancellingBeforehandDeletesNothing() async throws {
        let (stub, kept, account) = try signedIn(fallback: .empty(204)), apple = try apple()
        await #expect(throws: CancellationError.self) {
            try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await account.deleteAccount(of: kept, confirmedBy: apple)
            }.value
        }
        #expect(try stub.requests.isEmpty && account.session() == kept && !account.hasUnconfirmedDeletion(of: kept))
    }

    @Test func cancellingDoesNotLoseTheAnswer() async throws {
        let (stub, kept, account) = try signedIn(), gate = Gate(), apple = try apple()
        var held = StubCoordinator.Reply.empty(204)
        held.gate = gate
        stub.reply(with: [held])
        let deleting = Task { try await account.deleteAccount(of: kept, confirmedBy: apple) }
        _ = await stub.waitForRequests(1)
        deleting.cancel()
        gate.open()
        #expect(try await deleting.value == .deleted)
        #expect(keychain.items.isEmpty)
    }

    @Test func cancellingTheChecksLeavesThemForLater() async throws {
        let (stub, kept, account) = try signedIn(), apple = try apple()
        stub.reply(with: [.empty(504), accepted(kept), refused(at: Self.start)])
        clock.beforeEachPause { withUnsafeCurrentTask { $0?.cancel() } }
        await #expect(throws: CancellationError.self) {
            try await Task { try await account.deleteAccount(of: kept, confirmedBy: apple) }.value
        }
        #expect(try account.hasUnconfirmedDeletion(of: kept) && stub.requests.count == 2)
        #expect(try await account.checkDeletion(of: kept) == .deleted)
    }

    /// It doesn't say that nobody could be reached.
    @Test func cancellingTheLastCheckSaysNothing() async throws {
        let (stub, kept, account) = try unconfirmed(), gate = Gate()
        clock.pass(.seconds(75))
        var held = accepted(kept)
        held.gate = gate
        stub.reply(with: [held])
        let checking = Task { try await account.checkDeletion(of: kept) }
        _ = await stub.waitForRequests(1)
        checking.cancel()
        await #expect(throws: CancellationError.self) { try await checking.value }
        gate.open()
        #expect(try account.hasUnconfirmedDeletion(of: kept))
    }

    @Test func theDevicesOwnClocksGoForwards() async throws {
        let clock = DeviceClock(), before = clock.steady()
        try await clock.pause(.milliseconds(2))
        #expect(clock.steady() - before >= .milliseconds(2))
        #expect(abs(clock.now().timeIntervalSinceNow) < 60)
    }

    @Test func asksAboutNoDeletionThatWasNeverSent() async throws {
        let (stub, kept, account) = try signedIn()
        #expect(try await account.checkDeletion(of: kept) == nil && stub.requests.isEmpty)
        keychain.refuse(.copy, with: errSecInteractionNotAllowed)
        await #expect(throws: AccountError.keychain(errSecInteractionNotAllowed)) {
            try await account.checkDeletion(of: kept)
        }
        #expect(throws: AccountError.keychain(errSecInteractionNotAllowed)) {
            try account.hasUnconfirmedDeletion(of: kept)
        }
    }
}
