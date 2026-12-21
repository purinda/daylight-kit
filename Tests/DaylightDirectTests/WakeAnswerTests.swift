@testable import DaylightDirect
import DaylightIdentity
import Foundation
import Testing

/// Reading a host's answer to a wake request.
struct WakeAnswerTests {
    private static let hostID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    private let host: DeviceIdentity
    private let client: DeviceIdentity
    private let request: WakeRequest
    /// What the client checks the host's signatures with.
    private let verifier: PeerVerifier

    init() throws {
        host = try DeviceIdentity.generate(commonName: "Host")
        client = try DeviceIdentity.generate(commonName: "Client")
        let signer = try PeerSigner(identity: client, peerCertificate: host.certificate, role: .client)
        request = try WakeRequest(wire: WakeRequest.make(by: signer, for: Self.hostID))
        verifier = signer.verifier
    }

    private func hostSigner() throws -> PeerSigner {
        try PeerSigner(identity: host, peerCertificate: client.certificate, role: .host)
    }

    /// The signed part of an answer, laid out here without the kit's code.
    private func body(host: UUID = hostID, nonce: Data? = nil, port: [UInt8] = [0xC3, 0x50],
                      rest: Data = Data(count: 30)) -> Data {
        withUnsafeBytes(of: host.uuid) { Data($0) } + (nonce ?? request.nonce) + Data(port) + rest
    }

    /// An answer with `body`, signed by `signer`, or by the host.
    private func answer(_ body: Data, by signer: PeerSigner? = nil,
                        for purpose: SignaturePurpose = .answer) throws -> Data {
        Data("DLA1".utf8) + body + (try (signer ?? hostSigner()).sign(body, for: purpose))
    }

    private func read(_ wire: Data) -> Result<UInt16, WakeAnswer.Failure> {
        do throws(WakeAnswer.Failure) {
            return .success(try WakeAnswer(wire: wire, to: request, verifier: verifier).port)
        } catch { return .failure(error) }
    }

    @Test func readsThePortTheHostSigned() throws {
        let wire = try answer(body())
        #expect(wire.count == 324)
        #expect(read(wire) == .success(50_000))
        #expect(try read(answer(body(port: [0, 1]))) == .success(1))
        #expect(try read(answer(body(port: [0xFF, 0xFF]))) == .success(65_535))
        // A slice reads from its own start.
        #expect(read((Data([9]) + wire).dropFirst()) == .success(50_000))
    }

    @Test func refusesAnythingNotLaidOutAsAnAnswer() throws {
        let wire = try answer(body())
        #expect(read(Data()) == .failure(.malformed))
        #expect(read(wire.dropLast()) == .failure(.malformed))
        #expect(read(wire + Data([0])) == .failure(.malformed))
        // A wake request's magic.
        #expect(read(Data("DLW1".utf8) + wire.dropFirst(4)) == .failure(.malformed))
        // No port, and space the host keeps zero, each signed by the host.
        #expect(try read(answer(body(port: [0, 0]))) == .failure(.malformed))
        for index in [0, 29] {
            var rest = Data(count: 30)
            rest[index] = 1
            #expect(try read(answer(body(rest: rest))) == .failure(.malformed))
        }
    }

    @Test func refusesTheHostsAnswerToAnotherRequest() throws {
        #expect(try read(answer(body(host: UUID()))) == .failure(.otherRequest))
        var nonce = request.nonce
        nonce[15] ^= 1
        #expect(try read(answer(body(nonce: nonce))) == .failure(.otherRequest))
    }

    @Test func refusesAnAnswerThePairedHostDidNotSign() throws {
        // Changed after it was signed: the port, then the signature.
        var moved = try answer(body())
        moved[4 + 33] ^= 1
        #expect(read(moved) == .failure(.untrusted))
        var broken = try answer(body())
        broken[323] ^= 1
        #expect(read(broken) == .failure(.untrusted))
        // Another host paired with this client.
        let stranger = try PeerSigner(identity: .generate(), peerCertificate: client.certificate, role: .host)
        #expect(try read(answer(body(), by: stranger)) == .failure(.untrusted))
        // The host's own signature, made for another purpose.
        #expect(try read(answer(body(), for: .wake)) == .failure(.untrusted))
        #expect(try read(answer(body(), for: .claim)) == .failure(.untrusted))
        // This client's own signature, sent back to it.
        let own = try PeerSigner(identity: client, peerCertificate: host.certificate, role: .client)
        #expect(try read(answer(body(), by: own)) == .failure(.untrusted))
    }

    @Test func onlyTheClientThatAskedReadsTheAnswer() throws {
        let wire = try answer(body())
        #expect(throws: WakeAnswer.Failure.untrusted) {
            try WakeAnswer(wire: wire, to: request, verifier: hostSigner().verifier)
        }
        // Another client of the same host.
        let other = try PeerVerifier(localCertificate: DeviceIdentity.generate().certificate,
                                     peerCertificate: host.certificate, role: .client)
        #expect(throws: WakeAnswer.Failure.untrusted) { try WakeAnswer(wire: wire, to: request, verifier: other) }
    }
}
