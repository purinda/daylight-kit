import CryptoKit
@testable import DaylightDirect
import DaylightIdentity
import Foundation
import Network
import Testing

struct InternetInvitationTests {
    private let id = UUID()
    private let host: PeerSigner
    private let request: InternetInvitation
    private let pin = Data(repeating: 0x42, count: 32)
    private let clientCertificate = Data("one attempt".utf8)

    init() throws {
        let mac = try DeviceIdentity.generate()
        let phone = try DeviceIdentity.generate()
        host = try PeerSigner(identity: mac, peerCertificate: phone.certificate, role: .host)
        let signer = try PeerSigner(identity: phone, peerCertificate: mac.certificate, role: .client)
        let mapped = try InternetEndpoint(IPv4Address("8.8.4.4")!, port: 40000)
        request = try InternetInvitation(to: id, from: mapped, certificate: clientCertificate, signer: signer,
                                         now: Date(timeIntervalSince1970: 1))
    }

    private var invitation: Data { Data(request.wire[36..<100]) }
    private var acceptance: Data {
        let reference = Data(SHA256.hash(data: invitation).prefix(24))
        return reference + Data([1, 1, 1, 1, 0xc3, 0x50, 0, 0]) + pin
    }

    private func reply(_ body: Data, purpose: SignaturePurpose = .acceptance) throws -> Data {
        Data("DLC1".utf8) + body + (try host.sign(body, for: purpose))
    }

    @Test func matchesTheMacsSignedMessagesAndDirectionalProbes() throws {
        #expect(request.wire.count == 356)
        #expect(request.wire.prefix(36) == Data("DLI1".utf8) + host.pairID)
        let target = withUnsafeBytes(of: id.uuid) { Data($0) }
        let time = Data([0, 0, 0, 0, 0, 0, 3, 232])
        let address = Data([8, 8, 4, 4, 0x9c, 0x40, 0, 0])
        #expect(invitation == target + time + address + Data(SHA256.hash(data: clientCertificate)))
        try host.verify(invitation, signature: request.wire.suffix(256), for: .invitation)

        let answer = try reply(acceptance)
        let match = try request.accept((Data([0]) + answer).dropFirst())
        #expect(match.peer.address == IPv4Address("1.1.1.1"))
        #expect(match.peer.port == 50000)
        #expect(match.fingerprint == pin)
        let meeting = Data(SHA256.hash(data: invitation + acceptance))
        #expect(match.probe(from: .client) == Data("DLP2".utf8) + Data([2]) + meeting)
        #expect(match.probe(from: .host) == Data("DLP2".utf8) + Data([1]) + meeting)
    }

    @Test func rejectsModifiedOrUnrelatedMessagesEvenWithAVerifiableSignature() throws {
        var forged = try reply(acceptance)
        forged[28] ^= 1
        let wrongPurpose = try reply(acceptance, purpose: .answer)
        for bytes in [forged, wrongPurpose, Data(forged.dropLast()), forged + Data([0])] {
            #expect(throws: (any Error).self) { try request.accept(bytes) }
        }
        for offset in [0, 30, 31] {
            var changed = acceptance
            changed[offset] ^= 1
            let wire = try reply(changed)
            #expect(throws: (any Error).self) { try request.accept(wire) }
        }
        let reflected = acceptance.prefix(32) + invitation.suffix(32)
        let sameSocket = acceptance.prefix(24) + invitation[24..<30] + acceptance.suffix(34)
        let privateIP = acceptance.prefix(24) + Data([10]) + acceptance.suffix(39)
        for body in [reflected, sameSocket, privateIP] {
            let wire = try reply(body)
            #expect(throws: (any Error).self) { try request.accept(wire) }
        }
    }
}

struct STUNBindingTests {
    @Test func decodesOnlyACompleteMatchingTransaction() throws {
        let binding = try STUNBinding()
        #expect(binding.request.count == 20)
        #expect(binding.request.prefix(8) == Data([0, 1, 0, 0, 0x21, 0x12, 0xa4, 0x42]))
        let padding = Data([0x80, 0x22, 0, 1, 0x44, 0, 0, 0])
        let mapping = Data([0, 0x20, 0, 8, 0, 1, 0xbd, 0x52, 0x29, 0x1a, 0xa0, 0x46])
        let reply = Data([1, 1, 0, 20]) + binding.request.suffix(16) + padding + mapping
        let found = try binding.mappedEndpoint(in: reply, scope: .internet)
        #expect(found.address == IPv4Address("8.8.4.4"))
        #expect(found.port == 40000)
        #expect(throws: (any Error).self) { try STUNBinding().mappedEndpoint(in: reply, scope: .internet) }
        for i in [0, 3, 4, 15, 22, 29, 31, 33] {
            var invalid = reply
            invalid[i] ^= 1
            #expect(throws: (any Error).self) { try binding.mappedEndpoint(in: invalid, scope: .internet) }
        }
        var duplicate = reply + mapping
        duplicate[3] += 12
        for invalid in [duplicate, Data(reply.dropLast()), reply + Data([0])] {
            #expect(throws: (any Error).self) { try binding.mappedEndpoint(in: invalid, scope: .internet) }
        }
    }

    @Test(arguments: ["0.0.0.0", "10.1.2.3", "100.64.1.1", "100.127.0.1", "127.0.0.1", "169.254.1.2",
                      "172.16.1.1", "172.31.1.1", "192.0.0.1", "192.0.2.1", "192.88.99.1", "192.168.1.2",
                      "198.18.1.1", "198.19.0.1", "198.51.100.1", "203.0.113.255", "224.0.1.1", "255.255.255.255"])
    func rejectsSpecialAddresses(_ ip: String) throws {
        let address = try #require(IPv4Address(ip))
        #expect(throws: (any Error).self) { try InternetEndpoint(address, port: 10_000) }
    }

    @Test func separatesLoopbackAndPublicNetworksAndExcludesPrivilegedPorts() throws {
        let publicIP = try #require(IPv4Address("8.8.4.4"))
        #expect(throws: (any Error).self) { try InternetEndpoint(publicIP, port: 1023) }
        #expect(throws: (any Error).self) { try InternetEndpoint(publicIP, port: 1024, scope: .loopback) }
        _ = try InternetEndpoint(.loopback, port: 1024, scope: .loopback)
    }
}
