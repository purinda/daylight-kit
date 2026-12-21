import DaylightIdentity
import DaylightWire
import Foundation

/// A host's signed answer to a wake request sent to it on its own network:
/// the UDP port where it now listens for this device.
///
///     0..<4     "DLA1"
///     4..<68    signed body:
///                 0..<16   host ID
///                 16..<32  the request's nonce
///                 32..<34  UDP port, big-endian
///                 34..<64  zero
///     68..<324  RSA-PSS signature over the body by the host's pairing key
///
/// Anyone on the network can send a datagram that claims to be an answer.
/// Only an answer to this very request, signed by the paired host, can be
/// one, so the client ignores anything this refuses and keeps waiting.
struct WakeAnswer: Equatable, Sendable {
    enum Failure: Error, Equatable, Sendable {
        /// Not laid out as an answer, or it names no port.
        case malformed
        /// For another host or another request.
        case otherRequest
        /// Not signed by the paired host as an answer.
        case untrusted
    }

    static let size = 324
    private static let magic = Data("DLA1".utf8)

    /// The UDP port on the host's address to connect to.
    let port: UInt16

    /// Accepts `wire` only if it answers `request` and the host that
    /// `verifier`, the client's, checks signed it. The signature is checked
    /// last, as it costs the most.
    init(wire: Data, to request: WakeRequest, verifier: PeerVerifier) throws(Failure) {
        var reader = ByteReader(wire)
        let body: Data, signature: Data, host: Data, nonce: Data
        do {
            guard reader.remaining == Self.size, try reader.read(4) == Self.magic else { throw Failure.malformed }
            body = try reader.read(signedPayloadSize)
            signature = try reader.read(256)
            var fields = ByteReader(body)
            host = try fields.read(16)
            nonce = try fields.read(16)
            port = try fields.readBigEndian(UInt16.self)
            guard port != 0 else { throw Failure.malformed }
            try fields.skipZeros(30)
        } catch {
            throw .malformed
        }
        guard host == withUnsafeBytes(of: request.host.uuid, { Data($0) }), nonce == request.nonce else {
            throw .otherRequest
        }
        guard verifier.role == .client, verifier.pairID == request.pairID else { throw .untrusted }
        do { try verifier.verify(body, signature: signature, for: .answer) } catch { throw .untrusted }
    }
}
