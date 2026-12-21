import Foundation
import Testing
@testable import DaylightAccount

struct AccountSessionClientTests {
    @Test func reportsTheExpiryWhileTheSessionIsAccepted() async throws {
        let stub = try StubCoordinator([.json(200, #"{"expires_at":1800000000}"#)])
        let client = AccountSessionClient(origin: stub.origin, protocols: [StubProtocol.self])
        #expect(try await client.expiry(of: validToken) == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(stub.requests.first?.path == "/v1/auth/session")
        #expect(stub.requests.first?.headers["Cache-Control"] == "no-store")
    }

    @Test func reportsNoExpiryOnceTheSessionIsRefused() async throws {
        let stub = try StubCoordinator([.empty(401)])
        let client = AccountSessionClient(origin: stub.origin, protocols: [StubProtocol.self])
        #expect(try await client.expiry(of: validToken) == nil)
    }

    @Test func signsOutEvenIfTheSessionHadAlreadyEnded() async throws {
        let stub = try StubCoordinator([.empty(204), .empty(401), .empty(500)])
        let client = AccountSessionClient(origin: stub.origin, protocols: [StubProtocol.self])
        try await client.signOut(validToken)
        try await client.signOut(validToken)
        await #expect(throws: AccountError.httpStatus(500)) { try await client.signOut(validToken) }
        #expect(stub.requests.map(\.method) == ["DELETE", "DELETE", "DELETE"])
    }
}
