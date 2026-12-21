import Foundation
import Security
import Testing
@testable import DaylightIdentity

/// Self-signed certificates for keys a device identity never has, made in
/// memory with the kit's DER encoder.
enum TestCertificates {
    static func rsa(bits: Int, commonName: String = "Synthetic Host") throws -> (key: SecKey, der: Data) {
        let key = try makeKey(kSecAttrKeyTypeRSA, bits: bits)
        let publicKey = try exported(key)
        let subjectKey = DER.sequence([DER.sequence([DER.objectIdentifier([1, 2, 840, 113_549, 1, 1, 1]), DER.null]),
                                       DER.bitString(publicKey)])
        let algorithm = DER.sequence([DER.objectIdentifier([1, 2, 840, 113_549, 1, 1, 11]), DER.null])
        return (key, try selfSigned(key, subjectKey, algorithm, .rsaSignatureMessagePKCS1v15SHA256,
                                    commonName: commonName))
    }

    static func p256() throws -> Data {
        let key = try makeKey(kSecAttrKeyTypeECSECPrimeRandom, bits: 256)
        let point = try exported(key)
        let subjectKey = DER.sequence([DER.sequence([DER.objectIdentifier([1, 2, 840, 10045, 2, 1]),
                                                     DER.objectIdentifier([1, 2, 840, 10045, 3, 1, 7])]),
                                       DER.bitString(point)])
        let algorithm = DER.sequence([DER.objectIdentifier([1, 2, 840, 10045, 4, 3, 2])])
        return try selfSigned(key, subjectKey, algorithm, .ecdsaSignatureMessageX962SHA256)
    }

    /// The public key's external representation: PKCS #1 for RSA, an
    /// uncompressed point for elliptic curves.
    private static func exported(_ key: SecKey) throws -> Data {
        let publicKey = try #require(SecKeyCopyPublicKey(key))
        return try #require(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
    }

    private static func makeKey(_ type: CFString, bits: Int) throws -> SecKey {
        let attributes: [CFString: Any] = [kSecAttrKeyType: type, kSecAttrKeySizeInBits: bits,
                                           kSecAttrIsPermanent: false]
        return try #require(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
    }

    private static func selfSigned(_ key: SecKey, _ subjectKey: Data, _ algorithm: Data,
                                   _ signing: SecKeyAlgorithm, commonName: String = "Synthetic Host") throws -> Data {
        let name = DER.sequence([DER.set([DER.sequence([DER.objectIdentifier([2, 5, 4, 3]),
                                                        DER.utf8String(commonName)])])])
        let now = Date()
        let body = DER.sequence([
            DER.explicit(0, DER.integer(2)), DER.integer(1), algorithm, name,
            DER.sequence([DER.time(now.addingTimeInterval(-86_400)), DER.time(now.addingTimeInterval(86_400))]),
            name, subjectKey,
        ])
        let signature = try #require(SecKeyCreateSignature(key, signing, body as CFData, nil))
        return DER.sequence([body, algorithm, DER.bitString(signature as Data)])
    }
}
