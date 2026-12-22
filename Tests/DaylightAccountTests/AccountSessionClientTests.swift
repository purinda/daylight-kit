import Foundation
import Testing
@testable import DaylightAccount

struct AccountSessionClientTests {
    private func client(_ stub: StubCoordinator, pauses: PauseRecorder = PauseRecorder()) -> AccountSessionClient {
        AccountSessionClient(origin: stub.origin, protocols: [StubProtocol.self], retries: pauses.retries)
    }

    private func session(at origin: CoordinatorOrigin) -> AccountSession {
        AccountSession(origin: origin, token: validToken, expiresAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    // MARK: Checking the session

    @Test func saysWhileTheSessionIsAccepted() async throws {
        let stub = try StubCoordinator([.json(200, #"{"expires_at":1800000000}"#)])
        #expect(try await client(stub).standing(of: session(at: stub.origin)) == .accepted)
        let request = try #require(stub.requests.first)
        #expect(request.method == "GET" && request.path == "/v1/auth/session")
        #expect(request.headers["Cache-Control"] == "no-store")
        #expect(request.headers["Authorization"] == "Bearer \(String(repeating: "ab", count: 32))")
    }

    /// The coordinator's own clock decides when a session expires, so it
    /// also tells whether one could have.
    @Test func saysWhenTheCoordinatorRefusedTheSession() async throws {
        let dates: [(String?, TimeInterval?)] = [
            ("Fri, 15 Jan 2027 08:00:00 GMT", 1_800_000_000), ("Fri, 15 Jan 2027 08:00:00 +1000", nil),
            ("1800000000", nil), ("", nil), (nil, nil),
        ]
        for (sent, date) in dates {
            let stub = try StubCoordinator([.empty(401, headers: sent.map { ["Date": $0] } ?? [:])])
            #expect(try await client(stub).standing(of: session(at: stub.origin))
                    == .refused(date.map(Date.init(timeIntervalSince1970:))), "\(sent ?? "none")")
        }
    }

    @Test func asksAgainAboutTheSessionWhenItIsNotToldAnything() async throws {
        let stub = try StubCoordinator([.empty(502), .failing(.networkConnectionLost), .empty(401)])
        #expect(try await client(stub).standing(of: session(at: stub.origin)) == .refused(nil))
        let failing = try StubCoordinator([], fallback: .empty(503))
        await #expect(throws: AccountError.httpStatus(503)) {
            try await client(failing).standing(of: session(at: failing.origin))
        }
        #expect(stub.requests.count == 3 && failing.requests.count == 3)
    }

    @Test(arguments: [#"{"expires_at":1800000001}"#, #"{"expires_at":"soon"}"#, "{}", ""])
    func takesNoOtherAnswerForAcceptingTheSession(_ body: String) async throws {
        let stub = try StubCoordinator([.json(200, body)])
        await #expect(throws: AccountError.invalidResponse) {
            try await client(stub).standing(of: session(at: stub.origin))
        }
        #expect(stub.requests.count == 1)
    }

    // MARK: Deleting the account

    private func apple() throws -> AppleSignIn {
        try AppleSignIn(nonce: SignInNonce(String(repeating: "1e", count: 32)), code: Data("code".utf8))
    }

    @Test func asksToDeleteTheAccountOfTheSession() async throws {
        let stub = try StubCoordinator([.empty(204)])
        #expect(try await client(stub).deleteAccount(of: session(at: stub.origin), confirmedBy: apple()) == .deleted)
        let request = try #require(stub.requests.first)
        #expect(request.method == "POST" && request.path == "/v1/auth/account/delete")
        #expect(request.headers["Authorization"] == "Bearer \(String(repeating: "ab", count: 32))")
        #expect(request.headers["Content-Type"] == "application/json")
        let sent = try JSONDecoder().decode([String: String].self, from: request.body)
        #expect(sent == ["nonce": String(repeating: "1e", count: 32), "code": "code"])
    }

    /// The first request may have deleted the account, and it spent the
    /// person's confirmation, so there is never a second.
    @Test func tellsARefusedDeletionFromOneThatIsUnclear() async throws {
        let answers: [(StubCoordinator.Reply, AccountSessionClient.DeletionAnswer)] = [
            (.empty(400), .refused(.signInRefused)), (.empty(401), .refused(.notSignedIn)),
            (.empty(403), .refused(.differentAppleAccount)), (.empty(404), .refused(.httpStatus(404))),
            (.empty(429, headers: ["Retry-After": "1"]), .refused(.httpStatus(429))),
            (.empty(499), .refused(.httpStatus(499))),
            (.empty(503, headers: ["Daylight-Account": "kept"]), .refused(.httpStatus(503))),
            (.empty(503, headers: ["Daylight-Account": "Kept"]), .unclear),
            (.empty(503, headers: ["Daylight-Account": "kept, kept"]), .unclear),
            (.empty(503, headers: ["Daylight-Account": ""]), .unclear),
            (.empty(504, headers: ["Daylight-Account": "kept"]), .unclear),
            (.empty(500), .unclear), (.empty(502), .unclear), (.empty(503), .unclear), (.empty(504), .unclear),
            (.json(200, "{}"), .unclear), (.empty(302, headers: ["Location": "/"]), .unclear),
            (.failing(.networkConnectionLost), .unclear), (.failing(.timedOut), .unclear),
            (.failing(.secureConnectionFailed), .unclear), (.failing(.unknown), .unclear),
            (.failing(.notConnectedToInternet), .refused(.transport(.notConnectedToInternet))),
            (.failing(.cannotFindHost), .refused(.transport(.cannotFindHost))),
            (.failing(.serverCertificateUntrusted), .refused(.transport(.serverCertificateUntrusted))),
        ]
        for (reply, answer) in answers {
            let stub = try StubCoordinator([reply], fallback: .empty(204))
            #expect(try await client(stub).deleteAccount(of: session(at: stub.origin), confirmedBy: apple()) == answer)
            #expect(stub.requests.count == 1)
        }
    }

    /// Over real connections: one that hangs up once it has the request, and
    /// one that is never made.
    @Test func tellsALostDeletionFromOneNeverSent() async throws {
        let server = try HangingUpServer(), session = session(at: server.origin)
        let client = AccountSessionClient(origin: server.origin)
        #expect(try await client.deleteAccount(of: session, confirmedBy: apple()) == .unclear)
        #expect(server.requests == 1)
        server.stop()
        #expect(try await client.deleteAccount(of: session, confirmedBy: apple())
                == .refused(.transport(.cannotConnectToHost)))
        #expect(server.requests == 1)
    }

    // MARK: Ending the session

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
