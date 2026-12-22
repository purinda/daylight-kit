import Foundation
import Testing
@testable import DaylightAccount

/// Signing in with a code from Apple's sheet, against a stand-in
/// coordinator. Every code, nonce and token here is made up.
struct SignInTests {
    private static let nonce = String(repeating: "1e", count: 32)
    private static let token = String(repeating: "5c", count: 32)
    private static let code = "c0a7.example/code+0"

    private func client(_ stub: StubCoordinator) -> AccountSessionClient {
        AccountSessionClient(origin: stub.origin, protocols: [StubProtocol.self], retries: PauseRecorder().retries)
    }

    private func signIn() throws -> AppleSignIn {
        try AppleSignIn(nonce: SignInNonce(Self.nonce), code: Data(Self.code.utf8))
    }

    @Test func asksForANonceWithoutSayingWhoIsAsking() async throws {
        let stub = try StubCoordinator([.json(200, #"{"nonce":"\#(Self.nonce)"}"#)])
        #expect(try await client(stub).nonce().value == Self.nonce)
        let request = try #require(stub.requests.first)
        #expect(request.method == "POST" && request.path == "/v1/auth/apple/native/start" && request.body.isEmpty)
        #expect(request.headers["Authorization"] == nil && request.headers["Content-Type"] == nil)
    }

    @Test(arguments: [#"{}"#, #"{"nonce":""}"#, #"{"nonce":"1E1E"}"#, #"{"nonce":7}"#, "nonce"])
    func refusesAnythingButANonce(_ body: String) async throws {
        let stub = try StubCoordinator([.json(200, body)])
        await #expect(throws: AccountError.invalidResponse) { try await client(stub).nonce() }
    }

    @Test func redeemsTheCodeWithItsNonceForASession() async throws {
        let stub = try StubCoordinator([.json(200, #"{"token":"\#(Self.token)","expires_at":1800000000}"#)])
        let session = try await client(stub).signIn(with: signIn())
        #expect(try session == AccountSession(origin: stub.origin, token: SessionToken(Self.token),
                                              expiresAt: Date(timeIntervalSince1970: 1_800_000_000)))
        let request = try #require(stub.requests.first)
        #expect(request.method == "POST" && request.path == "/v1/auth/apple/native/exchange")
        #expect(request.headers["Content-Type"] == "application/json" && request.headers["Authorization"] == nil)
        let sent = try JSONDecoder().decode([String: String].self, from: request.body)
        #expect(sent == ["nonce": Self.nonce, "code": Self.code])
    }

    /// The nonce is spent whatever the answer, so a second try would fail
    /// for a reason of its own.
    @Test func neverSendsACodeTwice() async throws {
        let answers: [(StubCoordinator.Reply, AccountError)] = [
            (.empty(400), .signInRefused), (.empty(503), .httpStatus(503)), (.empty(302), .httpStatus(302)),
            (.failing(.networkConnectionLost), .transport(.networkConnectionLost)),
        ]
        for (reply, error) in answers {
            let stub = try StubCoordinator([reply])
            await #expect(throws: error) { try await client(stub).signIn(with: signIn()) }
            #expect(stub.requests.count == 1)
        }
    }

    @Test(arguments: [
        #"{"token":"5C5C","expires_at":1800000000}"#, #"{"token":"\#(token)"}"#,
        #"{"token":"\#(token)","expires_at":0}"#, #"{"token":"\#(token)","expires_at":"soon"}"#,
    ]) func refusesAnythingButASession(_ body: String) async throws {
        let stub = try StubCoordinator([.json(200, body)])
        await #expect(throws: AccountError.invalidResponse) { try await client(stub).signIn(with: signIn()) }
    }

    @Test func takesOnlyWhatCanBeACode() throws {
        let nonce = try SignInNonce(Self.nonce)
        _ = try AppleSignIn(nonce: nonce, code: Data(repeating: 0x61, count: 512))
        for bad in [Data(), Data(repeating: 0x61, count: 513), Data("a b".utf8), Data("a\n".utf8), Data([0xFF])] {
            #expect(throws: AccountError.invalidCredential) { try AppleSignIn(nonce: nonce, code: bad) }
        }
    }

    /// As text, as a debug description, and as a debugger or a failed test
    /// lists a value's parts.
    @Test func neverPrintsASecret() throws {
        let apple = try signIn()
        let session = try AccountSession(origin: CoordinatorOrigin(URL(string: "https://daylight.example")!),
                                         token: SessionToken(Self.token), expiresAt: .distantFuture)
        for value in [apple, apple.nonce, session, session.token] as [Any] {
            var printed = "\(value)" + String(reflecting: value)
            dump(value, to: &printed)
            #expect(!printed.isEmpty)
            for secret in [Self.nonce, Self.token, Self.code] { #expect(!printed.contains(secret)) }
        }
    }
}
