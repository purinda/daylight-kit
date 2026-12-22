import Foundation
import Security
import Testing
@testable import DaylightAccount

/// This device's account, against a stand-in coordinator and a Keychain in
/// memory. Every account, code and token here is made up.
struct DeviceAccountTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    private static let day: TimeInterval = 24 * 60 * 60
    private let keychain = SyntheticKeychain()

    private func account(_ stub: StubCoordinator) -> DeviceAccount {
        DeviceAccount(origin: stub.origin,
                      client: AccountSessionClient(origin: stub.origin, protocols: [StubProtocol.self]),
                      vault: vault(stub.origin), now: { Self.start })
    }

    private func vault(_ origin: CoordinatorOrigin) -> SessionVault {
        SessionVault(origin: origin, service: "test.account", calls: keychain.calls)
    }

    private func apple() throws -> AppleSignIn {
        try AppleSignIn(nonce: SignInNonce(String(repeating: "1e", count: 32)), code: Data("code".utf8))
    }

    private func session(_ stub: StubCoordinator, _ digits: String, days: Double = 30) throws -> AccountSession {
        AccountSession(origin: stub.origin, token: try SessionToken(String(repeating: digits, count: 32)),
                       expiresAt: Self.start + days * Self.day)
    }

    /// The coordinator's reply that makes `session`.
    private func made(_ session: AccountSession) -> StubCoordinator.Reply {
        let end = Int(session.expiresAt.timeIntervalSince1970)
        return .json(200, #"{"token":"\#(session.token.value)","expires_at":\#(end)}"#)
    }

    /// Each request as its method, the end of its path and whose it is.
    private func said(_ requests: [StubCoordinator.Recorded]) -> [String] {
        requests.map { request in
            let token = request.headers["Authorization"].map { " " + $0.dropFirst("Bearer ".count).prefix(2) } ?? ""
            return "\(request.method) \(request.path.split(separator: "/").last ?? "")\(token)"
        }
    }

    // MARK: Signing in

    @Test func keepsTheSessionItSignsInTo() async throws {
        let stub = try StubCoordinator([])
        let account = account(stub)
        #expect(try account.session() == nil)
        let expected = try session(stub, "a1")
        stub.reply(with: [.json(200, #"{"nonce":"\#(String(repeating: "1e", count: 32))"}"#), made(expected)])
        let signedIn = try await account.signIn(with: AppleSignIn(nonce: account.nonce(), code: Data("code".utf8)))
        #expect(signedIn == expected)
        // The next start finds it, without asking the coordinator.
        #expect(try self.account(stub).session() == expected)
        #expect(said(stub.requests) == ["POST start", "POST exchange"])
    }

    @Test func endsTheSessionThatANewOneReplaces() async throws {
        let stub = try StubCoordinator([])
        let old = try session(stub, "a1"), new = try session(stub, "b2")
        _ = try vault(stub.origin).replace(with: old)
        stub.reply(with: [made(new), .empty(204)])
        #expect(try await account(stub).signIn(with: apple()) == new)
        #expect(said(await stub.waitForRequests(2)) == ["POST exchange", "DELETE session a1"])
        #expect(try account(stub).session() == new)
    }

    /// An expired one has ended already.
    @Test func leavesAnExpiredSessionItReplacesAlone() async throws {
        let stub = try StubCoordinator([])
        _ = try vault(stub.origin).replace(with: session(stub, "a1", days: 0))
        stub.reply(with: [made(try session(stub, "b2")), made(try session(stub, "c3")), .empty(204)])
        _ = try await account(stub).signIn(with: apple())
        _ = try await account(stub).signIn(with: apple())
        #expect(said(await stub.waitForRequests(3)) == ["POST exchange", "POST exchange", "DELETE session b2"])
    }

    @Test func aRefusedSignInChangesNothing() async throws {
        let stub = try StubCoordinator([.empty(400), .empty(503)])
        let kept = try session(stub, "a1")
        _ = try vault(stub.origin).replace(with: kept)
        await #expect(throws: AccountError.signInRefused) { try await account(stub).signIn(with: apple()) }
        await #expect(throws: AccountError.httpStatus(503)) { try await account(stub).signIn(with: apple()) }
        #expect(try account(stub).session() == kept)
        #expect(said(stub.requests) == ["POST exchange", "POST exchange"])
    }

    @Test(arguments: [-1, 0, 31.1]) func endsASessionThatLastsNoTimeOrTooLong(_ days: Double) async throws {
        let stub = try StubCoordinator([])
        stub.reply(with: [made(try session(stub, "a1", days: days)), .empty(204)])
        await #expect(throws: AccountError.invalidResponse) { try await account(stub).signIn(with: apple()) }
        #expect(said(await stub.waitForRequests(2)) == ["POST exchange", "DELETE session a1"])
        #expect(try account(stub).session() == nil)
    }

    @Test func endsASessionTheKeychainWouldNotKeep() async throws {
        let stub = try StubCoordinator([])
        stub.reply(with: [made(try session(stub, "a1")), .empty(204)])
        keychain.refuse(.add, with: errSecNotAvailable)
        await #expect(throws: AccountError.keychain(errSecNotAvailable)) {
            try await account(stub).signIn(with: apple())
        }
        #expect(said(await stub.waitForRequests(2)) == ["POST exchange", "DELETE session a1"])
    }

    @Test func endsASessionThatComesAfterItsCallerHasGone() async throws {
        let stub = try StubCoordinator([]), gate = Gate()
        var late = made(try session(stub, "a1"))
        late.gate = gate
        stub.reply(with: [late, .empty(204)])
        let account = account(stub), apple = try apple()
        let signingIn = Task { try await account.signIn(with: apple) }
        _ = await stub.waitForRequests(1)
        signingIn.cancel()
        // It doesn't wait for the coordinator.
        await #expect(throws: CancellationError.self) { try await signingIn.value }
        gate.open()
        #expect(said(await stub.waitForRequests(2)) == ["POST exchange", "DELETE session a1"])
        #expect(try account.session() == nil && keychain.items.isEmpty)
    }

    // MARK: The session

    @Test func asksWhetherTheSessionIsStillAccepted() async throws {
        let stub = try StubCoordinator([])
        let kept = try session(stub, "a1"), account = account(stub)
        let end = Int(kept.expiresAt.timeIntervalSince1970)
        stub.reply(with: [.json(200, #"{"expires_at":\#(end)}"#), .empty(401), .empty(503),
                          .json(200, #"{"expires_at":\#(end + 1)}"#)])
        #expect(try await account.accepts(kept))
        #expect(try await !account.accepts(kept))
        await #expect(throws: AccountError.httpStatus(503)) { try await account.accepts(kept) }
        await #expect(throws: AccountError.invalidResponse) { try await account.accepts(kept) }
        #expect(said(stub.requests) == Array(repeating: "GET session a1", count: 4))
        // It needn't ask about one that has expired.
        #expect(try await !account.accepts(session(stub, "b2", days: 0)))
        #expect(stub.requests.count == 4)
    }

    @Test func sendsATokenOnlyToTheCoordinatorThatMadeIt() async throws {
        let stub = try StubCoordinator([]), other = try StubCoordinator([])
        let elsewhere = try session(other, "a1")
        await #expect(throws: AccountError.invalidOrigin) { try await account(stub).accepts(elsewhere) }
        #expect(stub.requests.isEmpty && other.requests.isEmpty)
    }

    @Test func aRefusingKeychainIsNotSignedOut() throws {
        let stub = try StubCoordinator([])
        keychain.refuse(.copy, with: errSecInteractionNotAllowed)
        #expect(throws: AccountError.keychain(errSecInteractionNotAllowed)) { try account(stub).session() }
    }
}
