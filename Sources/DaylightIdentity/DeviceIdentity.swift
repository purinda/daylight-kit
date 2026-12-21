import Foundation
import Security

public enum IdentityError: Error, Equatable, Sendable {
    /// The system could not create or use a key of the required kind.
    case key
    /// A certificate was empty, oversized, unreadable or not RSA-2048.
    case certificate
    /// Both ends presented the same certificate or key.
    case samePeer
    /// A payload had the wrong size for its purpose.
    case payload
    /// A signature did not verify for this pair, sender and purpose.
    case signature
}

/// This device's pairing identity: an RSA-2048 key and a self-signed
/// certificate for it. The Mac pins the certificate during local pairing,
/// and the key later signs wake requests and rendezvous claims.
///
/// Creating one touches no Keychain. Storing it is the app's job, in a
/// non-synchronising item readable only after first unlock.
public struct DeviceIdentity: Sendable {
    // A SecKey is immutable once created. The wrapper keeps it in this module.
    struct PrivateKey: @unchecked Sendable {
        let value: SecKey
    }

    /// The certificate's DER encoding, exactly as the Mac stores it.
    public let certificate: Data
    let privateKey: PrivateKey

    /// Makes a new key and a certificate valid for twenty years from `now`.
    /// The common name is informational: the Mac identifies a device by its
    /// whole certificate and shows the name sent with the pairing request.
    public static func generate(commonName: String = "Daylight Client", now: Date = Date()) throws(IdentityError) -> Self {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048,
            kSecAttrIsPermanent: false,
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else { throw .key }
        return try Self(privateKey: key, commonName: commonName, now: now)
    }

    /// Restores an identity from a stored key and its certificate, checking
    /// that they belong together.
    public init(privateKey: SecKey, certificate: Data) throws(IdentityError) {
        guard try Self.publicKeyBytes(of: privateKey) == Self.publicKeyBytes(certificate: certificate) else {
            throw .certificate
        }
        self.certificate = certificate
        self.privateKey = PrivateKey(value: privateKey)
    }

    /// Issues a certificate for an existing key. Internal: a device has one key.
    init(privateKey key: SecKey, commonName: String, now: Date) throws(IdentityError) {
        let publicKey = try Self.publicKeyBytes(of: key)
        var serial = Data(count: 16)
        guard serial.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) })
                == errSecSuccess else { throw .key }
        serial[0] &= 0x7F
        let validFrom = now.addingTimeInterval(-24 * 60 * 60)
        let validTo = Calendar(identifier: .gregorian).date(byAdding: .year, value: 20, to: now)!
        let algorithm = DER.sequence([DER.objectIdentifier(Self.sha256WithRSA), DER.null])
        let name = DER.sequence([DER.set([DER.sequence([DER.objectIdentifier(Self.commonName),
                                                        DER.utf8String(commonName)])])])
        let subjectKey = DER.sequence([
            DER.sequence([DER.objectIdentifier(Self.rsaEncryption), DER.null]),
            DER.bitString(publicKey),
        ])
        let body = DER.sequence([
            DER.explicit(0, DER.integer(2)),
            DER.unsignedInteger(serial),
            algorithm,
            name,
            DER.sequence([DER.time(validFrom), DER.time(validTo)]),
            name,
            subjectKey,
        ])
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                                    body as CFData, nil) as Data? else { throw .key }
        try self.init(privateKey: key, certificate: DER.sequence([body, algorithm, DER.bitString(signature)]))
    }

    /// The PKCS #1 public key of an RSA-2048 private key that can sign with
    /// both PSS (claims, wake requests) and PKCS #1 v1.5 (the certificate).
    static func publicKeyBytes(of privateKey: SecKey) throws(IdentityError) -> Data {
        guard SecKeyGetBlockSize(privateKey) == 256,
              SecKeyIsAlgorithmSupported(privateKey, .sign, .rsaSignatureMessagePSSSHA256),
              SecKeyIsAlgorithmSupported(privateKey, .sign, .rsaSignatureMessagePKCS1v15SHA256),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let bytes = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else { throw .key }
        return bytes
    }

    static func publicKey(certificate: Data) throws(IdentityError) -> SecKey {
        guard (1...8192).contains(certificate.count),
              let parsed = SecCertificateCreateWithData(nil, certificate as CFData),
              SecCertificateCopyData(parsed) as Data == certificate,
              let key = SecCertificateCopyKey(parsed),
              SecKeyGetBlockSize(key) == 256,
              SecKeyIsAlgorithmSupported(key, .verify, .rsaSignatureMessagePSSSHA256) else { throw .certificate }
        return key
    }

    static func publicKeyBytes(certificate: Data) throws(IdentityError) -> Data {
        guard let bytes = SecKeyCopyExternalRepresentation(try publicKey(certificate: certificate), nil) as Data?
        else { throw .certificate }
        return bytes
    }

    private static let rsaEncryption: [UInt64] = [1, 2, 840, 113_549, 1, 1, 1]
    private static let sha256WithRSA: [UInt64] = [1, 2, 840, 113_549, 1, 1, 11]
    private static let commonName: [UInt64] = [2, 5, 4, 3]
}
