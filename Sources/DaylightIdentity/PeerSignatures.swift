import CryptoKit
import Foundation
import Security

/// Which end of a pairing signed a message. The values are part of every
/// signed message, so a host's signature can never pass as a client's.
public enum PeerRole: UInt8, Sendable {
    case host = 1
    case client = 2

    var peer: Self { self == .host ? .client : .host }
}

/// Each purpose signs under its own context, so a signature made for one can
/// never be presented as another. The strings match the Daylight Mac app.
public enum SignaturePurpose: Sendable {
    /// An observed endpoint offered to the coordinator during rendezvous.
    case claim
    /// A client's request that the host connect with it, sent straight to
    /// the host or relayed by the account directory.
    case wake
    /// A host's answer to a request sent to it on its own network, naming
    /// the port where it listens for that client.
    case answer
    /// The client's observed Internet endpoint and one-use certificate.
    case invitation
    /// The host's endpoint and certificate for that particular invitation.
    case acceptance

    var context: String {
        switch self {
        case .invitation: "Daylight/Direct/Invitation/v1\0"
        case .acceptance: "Daylight/Direct/Acceptance/v1\0"
        case .claim: "Daylight/Direct/Claim/v1\0"
        case .wake: "Daylight/Direct/Wake/v1\0"
        case .answer: "Daylight/Direct/Answer/v1\0"
        }
    }
}

public enum PairID {
    /// Identifies one host and client pairing from both certificates. The
    /// coordinator matches on it, but it reveals nothing that signs or
    /// verifies.
    public static func derive(hostCertificate: Data, clientCertificate: Data) -> Data {
        var pair = Data("Daylight/Direct/Pair/v1\0".utf8)
        pair.append(contentsOf: SHA256.hash(data: hostCertificate))
        pair.append(contentsOf: SHA256.hash(data: clientCertificate))
        return Data(SHA256.hash(data: pair))
    }
}

/// Every signed payload is exactly this long.
public let signedPayloadSize = 64

/// Checks one paired peer's signatures using only the two pairing
/// certificates. It needs no private key.
public struct PeerVerifier: Sendable {
    // A SecKey is immutable once created. The wrapper keeps it in this module.
    private struct PublicKey: @unchecked Sendable {
        let value: SecKey
    }

    public let pairID: Data
    /// This end's role. Signatures are checked as coming from the other end.
    public let role: PeerRole
    private let key: PublicKey

    public init(localCertificate: Data, peerCertificate: Data, role: PeerRole) throws(IdentityError) {
        guard localCertificate != peerCertificate else { throw .samePeer }
        key = PublicKey(value: try DeviceIdentity.publicKey(certificate: peerCertificate))
        self.role = role
        pairID = role == .host
            ? PairID.derive(hostCertificate: localCertificate, clientCertificate: peerCertificate)
            : PairID.derive(hostCertificate: peerCertificate, clientCertificate: localCertificate)
    }

    public func verify(_ payload: Data, signature: Data, for purpose: SignaturePurpose) throws(IdentityError) {
        let message = try signedMessage(payload, pairID: pairID, sender: role.peer, purpose: purpose)
        guard signature.count == 256,
              SecKeyVerifySignature(key.value, .rsaSignatureMessagePSSSHA256,
                                    message as CFData, signature as CFData, nil) else { throw .signature }
    }
}

/// Signs this end's fixed-size payloads for one pairing.
public struct PeerSigner: Sendable {
    public let verifier: PeerVerifier
    private let identity: DeviceIdentity

    public var pairID: Data { verifier.pairID }
    public var role: PeerRole { verifier.role }

    public init(identity: DeviceIdentity, peerCertificate: Data, role: PeerRole) throws(IdentityError) {
        let verifier = try PeerVerifier(localCertificate: identity.certificate, peerCertificate: peerCertificate,
                                        role: role)
        guard try DeviceIdentity.publicKeyBytes(of: identity.privateKey.value)
                != DeviceIdentity.publicKeyBytes(certificate: peerCertificate) else { throw .samePeer }
        self.verifier = verifier
        self.identity = identity
    }

    public func sign(_ payload: Data, for purpose: SignaturePurpose) throws(IdentityError) -> Data {
        let message = try signedMessage(payload, pairID: pairID, sender: role, purpose: purpose)
        guard let signature = SecKeyCreateSignature(identity.privateKey.value, .rsaSignatureMessagePSSSHA256,
                                                    message as CFData, nil) as Data?,
              signature.count == 256 else { throw .key }
        return signature
    }

    public func verify(_ payload: Data, signature: Data, for purpose: SignaturePurpose) throws(IdentityError) {
        try verifier.verify(payload, signature: signature, for: purpose)
    }
}

/// Binds a fixed-size payload to one pair, direction, purpose and protocol
/// version. The pairing key never signs an arbitrary message.
func signedMessage(_ payload: Data, pairID: Data, sender: PeerRole,
                   purpose: SignaturePurpose) throws(IdentityError) -> Data {
    guard payload.count == signedPayloadSize else { throw .payload }
    var message = Data(purpose.context.utf8)
    message.append(pairID)
    message.append(sender.rawValue)
    message.append(payload)
    return message
}
