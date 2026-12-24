import CryptoKit
import DaylightIdentity
import DaylightWire
import Foundation
import Network

/// Only routable IPv4 endpoints are usable for Internet connections. The
/// isolated loopback test network cannot send to or receive from the Internet.
struct InternetEndpoint: Equatable, Sendable {
    enum Scope: Sendable { case internet, loopback }

    let address: IPv4Address
    let port: UInt16
    let scope: Scope

    init(_ address: IPv4Address, port: UInt16, scope: Scope = .internet) throws(WireError) {
        guard port >= 1024, address.interface == nil else { throw .malformed }
        switch scope {
        case .internet:
            guard Self.routable(address) else { throw .malformed }
        case .loopback:
            guard address == .loopback else { throw .malformed }
        }
        self.address = address
        self.port = port
        self.scope = scope
    }

    /// Exclude local, reserved, documentation, shared, benchmarking and
    /// multicast ranges even when advertised by an authenticated device.
    private static func routable(_ address: IPv4Address) -> Bool {
        let ip = Data(address.rawValue)
        switch ip[0] {
        case 0, 10, 127, 224...: return false
        case 100: return !(64...127).contains(ip[1])
        case 169: return ip[1] != 254
        case 172: return !(16...31).contains(ip[1])
        case 192:
            if ip[1] == 0 { return ip[2] != 0 && ip[2] != 2 }
            return ip[1] != 168 && !(ip[1] == 88 && ip[2] == 99)
        case 198: return ip[1] != 18 && ip[1] != 19 && !(ip[1] == 51 && ip[2] == 100)
        case 203: return ip[1] != 0 || ip[2] != 113
        default: return true
        }
    }

    var endpoint: NWEndpoint { .hostPort(host: .ipv4(address), port: .init(rawValue: port)!) }
}

/// The two signed directory messages bind a particular pairing, both public
/// UDP endpoints and two ephemeral QUIC identities to this attempt.
struct InternetInvitation: Sendable {
    struct Acceptance: Sendable {
        let peer: InternetEndpoint
        let fingerprint: Data
        private let meetingID: Data

        fileprivate init(peer: InternetEndpoint, fingerprint: Data, transcript: Data) {
            self.peer = peer
            self.fingerprint = fingerprint
            meetingID = Data(SHA256.hash(data: transcript))
        }

        func probe(from role: PeerRole) -> Data {
            Data("DLP2".utf8) + Data([role.rawValue]) + meetingID
        }
    }

    let wire: Data
    private let signed: Data
    private let mapped: InternetEndpoint
    private let verifier: PeerVerifier

    init(to host: UUID, from mapped: InternetEndpoint, certificate: Data, signer: PeerSigner,
         now: Date = Date()) throws {
        guard signer.role == .client else { throw WireError.malformed }
        var body = ByteWriter(capacity: signedPayloadSize)
        body.append(withUnsafeBytes(of: host.uuid) { Data($0) })
        body.appendBigEndian(UInt64(now.timeIntervalSince1970 * 1000))
        body.append(mapped.address.rawValue)
        body.appendBigEndian(mapped.port)
        body.appendZeros(2)
        body.append(SHA256.hash(data: certificate))

        self.mapped = mapped
        verifier = signer.verifier
        signed = body.data
        let signature = try signer.sign(signed, for: .invitation)
        wire = Data("DLI1".utf8) + signer.pairID + signed + signature
    }

    /// Verify before using any address from the directory. The first 24
    /// bytes identify the invitation, whose new certificate prevents replay.
    func accept(_ answer: Data) throws -> Acceptance {
        var packet = ByteReader(answer)
        guard try packet.read(4) == Data("DLC1".utf8) else { throw WireError.malformed }
        let payload = try packet.read(signedPayloadSize)
        let signature = try packet.read(256)
        try packet.finish()
        try verifier.verify(payload, signature: signature, for: .acceptance)

        var fields = ByteReader(payload)
        guard try fields.read(24) == Data(SHA256.hash(data: signed).prefix(24)),
              let address = try IPv4Address(fields.read(4)) else { throw WireError.malformed }
        let peer = try InternetEndpoint(address, port: fields.readBigEndian(UInt16.self), scope: mapped.scope)
        try fields.skipZeros(2)
        let pin = try fields.read(32)
        guard peer != mapped, pin != signed.suffix(32) else { throw WireError.malformed }
        return Acceptance(peer: peer, fingerprint: pin, transcript: signed + payload)
    }
}
