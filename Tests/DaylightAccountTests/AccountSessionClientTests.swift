import Foundation
import Testing
@testable import DaylightAccount

struct AccountSessionClientTests {
    private func client(_ stub: StubCoordinator, pauses: PauseRecorder = PauseRecorder()) -> AccountSessionClient {
        AccountSessionClient(origin: stub.origin, protocols: [StubProtocol.self], retries: pauses.retries)
    }

    @Test func reportsTheExpiryWhileTheSessionIsAccepted() async throws {
        let stub = try StubCoordinator([.json(200, #"{"expires_at":1800000000}"#)])
        let client = client(stub)
        #expect(try await client.expiry(of: validToken) == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(stub.requests.first?.path == "/v1/auth/session")
        #expect(stub.requests.first?.headers["Cache-Control"] == "no-store")
    }

    @Test func reportsNoExpiryOnceTheSessionIsRefused() async throws {
        let stub = try StubCoordinator([.empty(401)])
        let client = client(stub)
        #expect(try await client.expiry(of: validToken) == nil)
    }

    @Test func signsOutEvenIfTheSessionHadAlreadyEnded() async throws {
        let stub = try StubCoordinator([.empty(204), .empty(401)])
        let client = client(stub)
        try await client.signOut(validToken)
        try await client.signOut(validToken)
        #expect(stub.requests.map(\.method) == ["DELETE", "DELETE"])
        #expect(stub.requests.map(\.path) == ["/v1/auth/session", "/v1/auth/session"])
    }

    /// The first may have ended the session before its answer was lost, so
    /// the next is refused.
    @Test func triesAgainToEndASession() async throws {
        let stub = try StubCoordinator([.empty(503), .failing(.networkConnectionLost), .empty(401)])
        let pauses = PauseRecorder()
        try await client(stub, pauses: pauses).signOut(validToken)
        #expect(stub.requests.count == 3 && pauses.recorded.count == 2)
    }

    @Test func givesUpOnEndingASessionInTheEnd() async throws {
        let failing = try StubCoordinator([], fallback: .empty(500))
        await #expect(throws: AccountError.httpStatus(500)) { try await client(failing).signOut(validToken) }
        #expect(failing.requests.count == 3)
        let refusing = try StubCoordinator([], fallback: .empty(404))
        await #expect(throws: AccountError.httpStatus(404)) { try await client(refusing).signOut(validToken) }
        #expect(refusing.requests.count == 1)
    }
}
