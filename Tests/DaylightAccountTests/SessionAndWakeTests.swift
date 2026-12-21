import DaylightIdentity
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

struct WakeRequestTests {
    private static let hostID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    private let host: DeviceIdentity
    private let client: DeviceIdentity

    init() throws {
        host = try DeviceIdentity.generate(commonName: "Host")
        client = try DeviceIdentity.generate(commonName: "Client")
    }

    private func signer() throws -> PeerSigner {
        try PeerSigner(identity: client, peerCertificate: host.certificate, role: .client)
    }

    private func hostVerifier() throws -> PeerVerifier {
        try PeerVerifier(localCertificate: host.certificate, peerCertificate: client.certificate, role: .host)
    }

    @Test func laysOutTheRequestTheMacHostReads() throws {
        let now = Date(timeIntervalSince1970: 1_798_000_000.1239)
        let wire = try WakeRequest.make(by: signer(), for: Self.hostID, at: now)
        #expect(wire.count == 356)
        #expect(wire.prefix(4) == Data("DLW1".utf8))
        #expect(wire[4..<36] == (try signer().pairID))
        #expect(wire[36..<52] == Data([0x6F, 0x96, 0x19, 0xFF, 0x8B, 0x86, 0xD0, 0x11,
                                       0xB4, 0x2D, 0x00, 0xC0, 0x4F, 0xC9, 0x64, 0xFF]))
        #expect(wire[68..<76] == Data([0x00, 0x00, 0x01, 0xA2, 0xA1, 0x26, 0xBC, 0x7B])) // 1798000000123 ms
        #expect(wire[76..<100].allSatisfy { $0 == 0 })
    }

    @Test func theHostAcceptsAFreshRequestFromItsPairedClient() throws {
        let now = Date()
        let request = try WakeRequest(wire: WakeRequest.make(by: signer(), for: Self.hostID, at: now))
        try request.verify(host: Self.hostID, now: now.addingTimeInterval(59), verifier: hostVerifier())
    }

    @Test func theHostRefusesTheWrongHostAStaleRequestOrAnotherPair() throws {
        let now = Date()
        let request = try WakeRequest(wire: WakeRequest.make(by: signer(), for: Self.hostID, at: now))
        #expect(throws: WakeRequest.Failure.otherHost) {
            try request.verify(host: UUID(), now: now, verifier: hostVerifier())
        }
        #expect(throws: WakeRequest.Failure.expired) {
            try request.verify(host: Self.hostID, now: now.addingTimeInterval(61), verifier: hostVerifier())
        }
        let other = try DeviceIdentity.generate()
        let otherPair = try PeerVerifier(localCertificate: host.certificate, peerCertificate: other.certificate,
                                         role: .host)
        #expect(throws: WakeRequest.Failure.unknownPeer) {
            try request.verify(host: Self.hostID, now: now, verifier: otherPair)
        }
    }

    @Test func theHostRefusesATamperedRequest() throws {
        let now = Date()
        var wire = try WakeRequest.make(by: signer(), for: Self.hostID, at: now)
        wire[60] ^= 1 // inside the nonce
        let request = try WakeRequest(wire: wire)
        #expect(throws: WakeRequest.Failure.untrusted) {
            try request.verify(host: Self.hostID, now: now, verifier: hostVerifier())
        }
    }

    @Test func parsingChecksStructureOnly() throws {
        let wire = try WakeRequest.make(by: signer(), for: Self.hostID)
        #expect(throws: WakeRequest.Failure.malformed) { try WakeRequest(wire: wire.dropLast()) }
        #expect(throws: WakeRequest.Failure.malformed) { try WakeRequest(wire: wire + Data([0])) }
        var badMagic = wire
        badMagic[0] = UInt8(ascii: "X")
        #expect(throws: WakeRequest.Failure.malformed) { try WakeRequest(wire: badMagic) }
        var reserved = wire
        reserved[80] = 1
        #expect(throws: WakeRequest.Failure.malformed) { try WakeRequest(wire: reserved) }
        // A slice parses from its own start.
        #expect(try WakeRequest(wire: (Data([9]) + wire).dropFirst()).host == Self.hostID)
    }

    @Test func onlyAClientMakesWakeRequests() throws {
        let hostSide = try PeerSigner(identity: host, peerCertificate: client.certificate, role: .host)
        #expect(throws: WakeRequest.Failure.untrusted) { try WakeRequest.make(by: hostSide, for: Self.hostID) }
    }

    @Test func eachRequestHasItsOwnNonce() throws {
        let first = try WakeRequest(wire: WakeRequest.make(by: signer(), for: Self.hostID))
        let second = try WakeRequest(wire: WakeRequest.make(by: signer(), for: Self.hostID))
        #expect(first.nonce != second.nonce)
    }
}
