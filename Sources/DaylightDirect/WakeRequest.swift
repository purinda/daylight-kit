import DaylightIdentity
import DaylightWire
import Foundation
import Security

/// A paired client's signed request that one host connect with it. On the
/// host's own network it goes straight to the host. Over the internet the
/// account directory relays it without reading it. Only the host's own
/// pairing record can verify it, and verifying it grants nothing but an
/// attempt to connect with that already paired, allowed device.
///
///     0..<4      "DLW1"
///     4..<36     pair ID, from both pairing certificates
///     36..<100   signed body:
///                  0..<16   host ID
///                  16..<32  random nonce
///                  32..<40  issue time, Unix milliseconds, big-endian
///                  40..<64  zero
///     100..<356  RSA-PSS signature over the body by the client's pairing key
///
/// The layout matches the Daylight Mac host's `DirectWakeRequest`.
public struct WakeRequest: Equatable, Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case malformed, otherHost, expired, unknownPeer, untrusted
    }

    public static let size = 356
    static let magic = Data("DLW1".utf8)
    /// Generous enough for the directory's 30-second hold and modest clock skew.
    public static let window: TimeInterval = 60

    public let pairID: Data
    public let host: UUID
    public let nonce: Data
    /// Kept exactly as signed. A floating-point date would not round-trip.
    public let issuedMilliseconds: UInt64
    public let signature: Data

    public var issued: Date { Date(timeIntervalSince1970: TimeInterval(issuedMilliseconds) / 1000) }

    /// The client's request, ready to send to the host or to
    /// `DirectoryClient.requestConnection` in DaylightAccount.
    public static func make(by signer: PeerSigner, for host: UUID, at now: Date = Date()) throws -> Data {
        guard signer.role == .client else { throw Failure.untrusted }
        var nonce = Data(count: 16)
        let status = nonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure.untrusted }
        let milliseconds = UInt64(max(0, (now.timeIntervalSince1970 * 1000).rounded(.down)))
        let body = Self.body(host: host, nonce: nonce, issued: milliseconds)
        return Self.magic + signer.pairID + body + (try signer.sign(body, for: .wake))
    }

    /// Checks structure only. A parsed request is not yet authenticated.
    public init(wire: Data) throws(Failure) {
        var reader = ByteReader(wire)
        do {
            guard reader.remaining == Self.size, try reader.read(4) == Self.magic else { throw Failure.malformed }
            pairID = try reader.read(32)
            host = try reader.read(16).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
            nonce = try reader.read(16)
            issuedMilliseconds = try reader.readBigEndian(UInt64.self)
            try reader.skipZeros(24)
            signature = try reader.read(256)
            try reader.finish()
        } catch {
            throw .malformed
        }
    }

    public var body: Data { Self.body(host: host, nonce: nonce, issued: issuedMilliseconds) }

    private static func body(host: UUID, nonce: Data, issued milliseconds: UInt64) -> Data {
        var body = ByteWriter(capacity: signedPayloadSize)
        withUnsafeBytes(of: host.uuid) { body.append($0) }
        body.append(nonce)
        body.appendBigEndian(milliseconds)
        body.appendZeros(24)
        return body.data
    }

    /// Accepts only a fresh request for this host, signed by the paired
    /// client its pair ID names. Replays are refused separately, by the host.
    public func verify(host expected: UUID, now: Date, verifier: PeerVerifier) throws(Failure) {
        guard host == expected else { throw .otherHost }
        guard abs(issued.timeIntervalSince(now)) <= Self.window else { throw .expired }
        guard verifier.pairID == pairID else { throw .unknownPeer }
        do { try verifier.verify(body, signature: signature, for: .wake) } catch { throw .untrusted }
    }
}
