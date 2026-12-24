@testable import DaylightIdentity
import Foundation
import Security
import Testing

struct PeerSignatureTests {
    private let host: DeviceIdentity
    private let client: DeviceIdentity

    init() throws {
        host = try DeviceIdentity.generate(commonName: "Host")
        client = try DeviceIdentity.generate(commonName: "Client")
    }

    @Test func derivesThePairIDTheMacDerives() {
        // Computed independently: SHA-256 over the context, then the SHA-256
        // of the host's certificate, then the SHA-256 of the client's.
        let pairID = PairID.derive(hostCertificate: Data("host-certificate".utf8),
                                   clientCertificate: Data("client-certificate".utf8))
        #expect(pairID.hexadecimal == "7319d21d4743c62470c7ca8e2f85f42f9969ef86e448c25a552c863b63b68f4a")
    }

    @Test func bothEndsAgreeOnThePairID() throws {
        let hostSide = try PeerSigner(identity: host, peerCertificate: client.certificate, role: .host)
        let clientSide = try PeerSigner(identity: client, peerCertificate: host.certificate, role: .client)
        #expect(hostSide.pairID == clientSide.pairID)
        #expect(hostSide.pairID == PairID.derive(hostCertificate: host.certificate,
                                                 clientCertificate: client.certificate))
    }

    @Test func aClientSignatureVerifiesAtTheHost() throws {
        let clientSide = try PeerSigner(identity: client, peerCertificate: host.certificate, role: .client)
        let hostSide = try PeerVerifier(localCertificate: host.certificate, peerCertificate: client.certificate,
                                        role: .host)
        let payload = Data((0..<64).map { UInt8($0) })
        let signature = try clientSide.sign(payload, for: .wake)
        #expect(signature.count == 256)
        try hostSide.verify(payload, signature: signature, for: .wake)
    }

    @Test func signsTheSameMessageLayoutAsTheMac() throws {
        let clientSide = try PeerSigner(identity: client, peerCertificate: host.certificate, role: .client)
        let payload = Data(repeating: 0x5A, count: 64)
        let signature = try clientSide.sign(payload, for: .claim)
        // context, pair ID, sender role, payload: built here without the kit.
        let message = Data("Daylight/Direct/Claim/v1\0".utf8) + clientSide.pairID + Data([2]) + payload
        let key = try DeviceIdentity.publicKey(certificate: client.certificate)
        #expect(SecKeyVerifySignature(key, .rsaSignatureMessagePSSSHA256, message as CFData,
                                      signature as CFData, nil))
    }

    @Test(arguments: [(SignaturePurpose.claim, "Claim"), (.wake, "Wake"), (.answer, "Answer"),
                      (.invitation, "Invitation"), (.acceptance, "Acceptance")])
    func signsEachPurposeUnderItsOwnContext(_ purpose: SignaturePurpose, _ name: String) throws {
        let hostSide = try PeerSigner(identity: host, peerCertificate: client.certificate, role: .host)
        let payload = Data(repeating: 0xA5, count: 64)
        let signature = try hostSide.sign(payload, for: purpose)
        let message = Data("Daylight/Direct/\(name)/v1\0".utf8) + hostSide.pairID + Data([1]) + payload
        let key = try DeviceIdentity.publicKey(certificate: host.certificate)
        #expect(SecKeyVerifySignature(key, .rsaSignatureMessagePSSSHA256, message as CFData,
                                      signature as CFData, nil))
    }

    @Test func aSignatureForOnePurposeNeverPassesForAnother() throws {
        let clientSide = try PeerSigner(identity: client, peerCertificate: host.certificate, role: .client)
        let hostSide = try PeerVerifier(localCertificate: host.certificate, peerCertificate: client.certificate,
                                        role: .host)
        let payload = Data(repeating: 1, count: 64)
        let purposes: [SignaturePurpose] = [.claim, .wake, .answer, .invitation, .acceptance]
        for signed in purposes {
            let signature = try clientSide.sign(payload, for: signed)
            for checked in purposes where checked != signed {
                #expect(throws: IdentityError.signature) {
                    try hostSide.verify(payload, signature: signature, for: checked)
                }
            }
        }
    }

    @Test func aSignatureNeverPassesAsComingFromTheOtherEnd() throws {
        let clientSide = try PeerSigner(identity: client, peerCertificate: host.certificate, role: .client)
        let payload = Data(repeating: 2, count: 64)
        let signature = try clientSide.sign(payload, for: .claim)
        // The client's own verifier expects the host's key and the host's role.
        #expect(throws: IdentityError.signature) {
            try clientSide.verify(payload, signature: signature, for: .claim)
        }
    }

    @Test func aChangedPayloadOrSignatureFails() throws {
        let clientSide = try PeerSigner(identity: client, peerCertificate: host.certificate, role: .client)
        let hostSide = try PeerVerifier(localCertificate: host.certificate, peerCertificate: client.certificate,
                                        role: .host)
        var payload = Data(repeating: 3, count: 64)
        var signature = try clientSide.sign(payload, for: .wake)
        payload[10] ^= 1
        #expect(throws: IdentityError.signature) { try hostSide.verify(payload, signature: signature, for: .wake) }
        payload[10] ^= 1
        signature[0] ^= 1
        #expect(throws: IdentityError.signature) { try hostSide.verify(payload, signature: signature, for: .wake) }
        #expect(throws: IdentityError.signature) {
            try hostSide.verify(payload, signature: signature.dropLast(), for: .wake)
        }
    }

    @Test func aSignatureFromAnotherPairingFails() throws {
        let stranger = try DeviceIdentity.generate()
        let strangerSide = try PeerSigner(identity: stranger, peerCertificate: host.certificate, role: .client)
        let hostSide = try PeerVerifier(localCertificate: host.certificate, peerCertificate: client.certificate,
                                        role: .host)
        let payload = Data(repeating: 4, count: 64)
        let signature = try strangerSide.sign(payload, for: .wake)
        #expect(throws: IdentityError.signature) { try hostSide.verify(payload, signature: signature, for: .wake) }
    }

    @Test func onlyFixedSizePayloadsAreSigned() throws {
        let clientSide = try PeerSigner(identity: client, peerCertificate: host.certificate, role: .client)
        #expect(throws: IdentityError.payload) { try clientSide.sign(Data(count: 63), for: .wake) }
        #expect(throws: IdentityError.payload) { try clientSide.sign(Data(count: 65), for: .claim) }
    }

    @Test func refusesToPairWithItself() throws {
        #expect(throws: IdentityError.samePeer) {
            try PeerSigner(identity: client, peerCertificate: client.certificate, role: .client)
        }
        // A different certificate for the same key is the same peer too.
        let reissued = try DeviceIdentity(privateKey: client.privateKey.value, commonName: "Reissued", now: Date())
        #expect(reissued.certificate != client.certificate)
        #expect(throws: IdentityError.samePeer) {
            try PeerSigner(identity: client, peerCertificate: reissued.certificate, role: .host)
        }
    }
}

extension Data {
    var hexadecimal: String { map { String(format: "%02x", $0) }.joined() }
}
