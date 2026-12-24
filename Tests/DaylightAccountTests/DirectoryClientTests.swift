import Foundation
import os
import Testing
@testable import DaylightAccount

struct DirectoryClientTests {
    private static let hostID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!

    private func client(_ stub: StubCoordinator, pauses: PauseRecorder = PauseRecorder(),
                        onUnauthorized: @escaping @Sendable () -> Void = {}) -> DirectoryClient {
        DirectoryClient(session: AccountSession(origin: stub.origin, token: validToken, expiresAt: .distantFuture),
                        protocols: [StubProtocol.self], retries: pauses.retries, onUnauthorized: onUnauthorized)
    }

    @Test func listsHostsWithTheBearerTokenAndNoCookiesOrCache() async throws {
        let stub = try StubCoordinator([.json(200, """
            {"hosts":[{"id":"6f9619ff-8b86-d011-b42d-00c04fc964ff","name":"Studio Mac"}]}
            """)])
        let hosts = try await client(stub).hosts()
        #expect(hosts.map(\.name) == ["Studio Mac"])
        #expect(hosts.map(\.id) == [Self.hostID])
        let request = try #require(stub.requests.first)
        #expect(request.method == "GET")
        #expect(request.path == "/v1/hosts")
        #expect(request.headers["Authorization"] == "Bearer \(String(repeating: "ab", count: 32))")
        #expect(request.headers["Accept"] == "application/json")
        #expect(request.headers["Cookie"] == nil)
    }

    @Test(arguments: [
        #"{"hosts":[{"id":"6f9619ff-8b86-d011-b42d-00c04fc964ff","name":" Studio"}]}"#,
        #"{"hosts":[{"id":"6f9619ff-8b86-d011-b42d-00c04fc964ff","name":"Studio\u202e"}]}"#,
        #"{"hosts":[{"id":"6f9619ff-8b86-d011-b42d-00c04fc964ff","name":""}]}"#,
        #"{"hosts":[{"id":"00000000-0000-0000-0000-000000000000","name":"Zero"}]}"#,
        #"{"hosts":[{"id":"6f9619ff8b86d011b42d00c04fc964ff","name":"Unhyphenated"}]}"#,
        #"{"hosts":[{"id":"6f9619ff-8b86-d011-b42d-00c04fc964ff","name":"A"},{"id":"6f9619ff-8b86-d011-b42d-00c04fc964ff","name":"B"}]}"#,
        #"{"hosts":"none"}"#,
    ])
    func refusesTheWholeListIfAnyEntryIsInvalid(_ body: String) async throws {
        let stub = try StubCoordinator([.json(200, body)])
        await #expect(throws: AccountError.invalidResponse) { try await client(stub).hosts() }
    }

    @Test func refusesMoreThanThirtyTwoHosts() async throws {
        let entries = (0..<33).map { index in
            #"{"id":"6f9619ff-8b86-d011-b42d-\#(String(format: "%012lx", index + 1))","name":"Mac \#(index)"}"#
        }
        let stub = try StubCoordinator([.json(200, #"{"hosts":[\#(entries.joined(separator: ","))]}"#)])
        await #expect(throws: AccountError.invalidResponse) { try await client(stub).hosts() }
    }

    @Test func refusesAnythingButUncompressedJSON() async throws {
        let html = try StubCoordinator([StubCoordinator.Reply(status: 200, headers: ["Content-Type": "text/html"],
                                                              body: Data(#"{"hosts":[]}"#.utf8))])
        await #expect(throws: AccountError.invalidResponse) { try await client(html).hosts() }
        let compressed = try StubCoordinator([.json(200, #"{"hosts":[]}"#, headers: ["Content-Encoding": "br"])])
        await #expect(throws: AccountError.invalidResponse) { try await client(compressed).hosts() }
    }

    @Test func refusesALargeBody() async throws {
        let padding = String(repeating: " ", count: 16 * 1024)
        let stub = try StubCoordinator([.json(200, #"{"hosts":[]}"# + padding)])
        await #expect(throws: AccountError.responseTooLarge) { try await client(stub).hosts() }
    }

    @Test func reportsAnEndedSessionOnce() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let stub = try StubCoordinator([.empty(401)])
        await #expect(throws: AccountError.httpStatus(401)) {
            try await client(stub, onUnauthorized: { count.withLock { $0 += 1 } }).hosts()
        }
        #expect(count.withLock { $0 } == 1)
    }

    @Test func sendsTheWakeRequestAsBase64AndReturnsTheReceipt() async throws {
        let stub = try StubCoordinator([.json(202, #"{"id":"11111111-2222-3333-4444-555555555555","expires_in":30}"#)])
        let payload = Data((0..<200).map { UInt8($0) })
        let receipt = try await client(stub).requestConnection(to: Self.hostID, payload: payload)
        #expect(receipt == ConnectionRequestReceipt(id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
                                                    expiresIn: .seconds(30)))
        let request = try #require(stub.requests.first)
        #expect(request.method == "POST")
        #expect(request.path == "/v1/hosts/6f9619ff-8b86-d011-b42d-00c04fc964ff/requests")
        #expect(request.headers["Content-Type"] == "application/json")
        let sent = try JSONDecoder().decode([String: String].self, from: request.body)
        #expect(sent == ["request": payload.base64EncodedString()])
    }

    @Test func refusesPayloadsAndHostsItCannotSend() async throws {
        let stub = try StubCoordinator([])
        await #expect(throws: AccountError.invalidPayload) {
            try await client(stub).requestConnection(to: Self.hostID, payload: Data())
        }
        await #expect(throws: AccountError.invalidPayload) {
            try await client(stub).requestConnection(to: Self.hostID, payload: Data(count: 513))
        }
        await #expect(throws: AccountError.invalidHost) {
            try await client(stub).requestConnection(to: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
                                                     payload: Data([1]))
        }
        #expect(stub.requests.isEmpty)
    }

    @Test func retriesServerErrorsAndThrottlingThenSucceeds() async throws {
        let pauses = PauseRecorder()
        let stub = try StubCoordinator([
            .empty(503),
            .empty(429, headers: ["Retry-After": "2"]),
            .json(202, #"{"id":"11111111-2222-3333-4444-555555555555","expires_in":30}"#),
        ])
        _ = try await client(stub, pauses: pauses).requestConnection(to: Self.hostID, payload: Data([1]))
        #expect(stub.requests.count == 3)
        #expect(pauses.recorded == [.microseconds(187_500), .seconds(2)])
    }

    @Test func doesNotRetryARefusal() async throws {
        let stub = try StubCoordinator([.empty(403), .json(202, "{}")])
        await #expect(throws: AccountError.httpStatus(403)) {
            try await client(stub).requestConnection(to: Self.hostID, payload: Data([1]))
        }
        #expect(stub.requests.count == 1)
    }

    @Test func givesUpAfterThreeAttempts() async throws {
        let stub = try StubCoordinator([], fallback: .failing(.networkConnectionLost))
        await #expect(throws: AccountError.transport(.networkConnectionLost)) {
            try await client(stub).requestConnection(to: Self.hostID, payload: Data([1]))
        }
        #expect(stub.requests.count == 3)
    }

    @Test func withdrawsAReceiptThatArrivesAfterTheCallerHasGone() async throws {
        let gate = Gate()
        var queued = StubCoordinator.Reply.json(202, #"{"id":"11111111-2222-3333-4444-555555555555","expires_in":30}"#)
        queued.gate = gate
        let stub = try StubCoordinator([queued, .empty(204)])
        let directory = client(stub)
        let attempt = Task { try await directory.requestConnection(to: Self.hostID, payload: Data([1])) }
        // The directory has the request, then the caller leaves before the receipt arrives.
        _ = await stub.waitForRequests(1)
        attempt.cancel()
        await #expect(throws: CancellationError.self) { try await attempt.value }
        gate.open()

        let requests = await stub.waitForRequests(2)
        #expect(requests.map(\.method) == ["POST", "DELETE"])
        #expect(requests.last?.path
                == "/v1/hosts/6f9619ff-8b86-d011-b42d-00c04fc964ff/requests/11111111-2222-3333-4444-555555555555")
        // Exactly once: nothing else follows.
        try await Task.sleep(for: .milliseconds(200))
        #expect(stub.requests.count == 2)
    }

    @Test func pollsForOnlyThisDevicesAnswerUsingItsSession() async throws {
        let stub = try StubCoordinator([.empty(204), .json(200, #"{"answer":"AQID"}"#)])
        let directory = client(stub)
        let id = UUID(uuidString: "11111111-2222-3333-4444-55555555555A")!
        let waiting = try await directory.connectionAnswer(to: id, from: Self.hostID)
        #expect(waiting == nil)
        let answer = try await directory.connectionAnswer(to: id, from: Self.hostID)
        #expect(answer == Data([1, 2, 3]))
        #expect(stub.requests.count == 2)
        for request in stub.requests {
            #expect(request.method == "GET")
            #expect(request.query == "wait=3")
            #expect(request.path
                    == "/v1/hosts/6f9619ff-8b86-d011-b42d-00c04fc964ff/requests/11111111-2222-3333-4444-55555555555a/answer")
            #expect(request.headers["Authorization"] == "Bearer \(String(repeating: "ab", count: 32))")
        }
    }

    @Test(arguments: ["", "*", Data(count: 513).base64EncodedString()])
    func refusesMalformedOrOversizedAnswers(_ payload: String) async throws {
        let stub = try StubCoordinator([.json(200, #"{"answer":"\#(payload)"}"#)])
        await #expect(throws: AccountError.invalidResponse) {
            try await client(stub).connectionAnswer(to: UUID(), from: Self.hostID)
        }
    }

    @Test func aRefusedAnswerEndsTheSessionWithoutRetrying() async throws {
        let stub = try StubCoordinator([.empty(401)])
        let count = OSAllocatedUnfairLock(initialState: 0)
        await #expect(throws: AccountError.httpStatus(401)) {
            try await client(stub, onUnauthorized: { count.withLock { $0 += 1 } })
                .connectionAnswer(to: UUID(), from: Self.hostID)
        }
        #expect(count.withLock { $0 } == 1)
        #expect(stub.requests.count == 1)
    }

    @Test func withdrawsARequestOnRequest() async throws {
        let stub = try StubCoordinator([.empty(204)])
        try await client(stub).cancelConnectionRequest(UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
                                                       to: Self.hostID)
        #expect(stub.requests.first?.method == "DELETE")
    }
}
