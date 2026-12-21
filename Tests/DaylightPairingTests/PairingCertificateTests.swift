import DaylightIdentity
import Foundation
import Security
import Testing
@testable import DaylightPairing

struct PairingCertificateTests {
    @Test func writesPEMWithSixtyFourCharacterLines() {
        // Expected text from Python's base64 module.
        let line = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4v"
        #expect(PairingCertificate.pem(Data(0..<48)) == Data(
            "-----BEGIN CERTIFICATE-----\n\(line)\n-----END CERTIFICATE-----\n".utf8))
        #expect(PairingCertificate.pem(Data(0..<49)) == Data(
            "-----BEGIN CERTIFICATE-----\n\(line)\nMA==\n-----END CERTIFICATE-----\n".utf8))
    }

    @Test func readsBackItsOwnPEMAndPEMWithOtherLineEndings() throws {
        let der = try DeviceIdentity.generate().certificate
        let pem = PairingCertificate.pem(der)
        #expect(try PairingCertificate(pem: pem).der == der)
        let crlf = String(decoding: pem, as: UTF8.self).replacingOccurrences(of: "\n", with: "\r\n")
        #expect(try PairingCertificate(pem: Data(crlf.utf8)).der == der)
    }

    @Test func refusesPEMThatIsNotOneCertificate() throws {
        let text = String(decoding: PairingCertificate.pem(try DeviceIdentity.generate().certificate), as: UTF8.self)
        var lines = text.split(separator: "\n").map(String.init)
        let cases = [
            lines.dropLast().joined(separator: "\n"),
            lines.dropFirst().joined(separator: "\n"),
            text.replacingOccurrences(of: "CERTIFICATE", with: "PUBLIC KEY"),
            "-----BEGIN CERTIFICATE-----\n-----END CERTIFICATE-----\n",
            text + String(repeating: "\n", count: 16 * 1024),
        ]
        lines[1] = "!" + lines[1].dropFirst()
        for pem in cases + [lines.joined(separator: "\n")] {
            #expect(throws: PairingError.unverified) { try PairingCertificate(pem: Data(pem.utf8)) }
        }
        let notACertificate = PairingCertificate.pem(Data(0..<200))
        #expect(throws: PairingError.unverified) { try PairingCertificate(pem: notACertificate) }
    }

    @Test func findsTheSignatureValueAtTheEndOfTheCertificate() throws {
        // A self-signed RSA-2048 certificate ends with its 256-byte signature.
        let der = try DeviceIdentity.generate().certificate
        #expect(PairingCertificate.signatureValue(der) == der.suffix(256))
        #expect(try PairingCertificate(der: der).signature == der.suffix(256))
    }

    #if os(macOS)
    @Test func readsTheSameSignatureValueAsTheMac() throws {
        for der in [try DeviceIdentity.generate().certificate, try TestCertificates.rsa(bits: 3072).der] {
            let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
            let values = SecCertificateCopyValues(certificate, [kSecOIDX509V1Signature] as CFArray, nil)
            let property = (values as? [String: Any])?[kSecOIDX509V1Signature as String] as? [String: Any]
            let expected = try #require(property?[kSecPropertyKeyValue as String] as? Data)
            #expect(PairingCertificate.signatureValue(der) == expected)
        }
    }
    #endif

    @Test func refusesDERWithoutAPlainSignatureValue() throws {
        let der = try DeviceIdentity.generate().certificate
        var unusedBits = der
        unusedBits[unusedBits.endIndex - 257] = 1
        for broken in [der.dropLast(), der + Data([0]), unusedBits, Data([0x30, 0x80, 0x00, 0x00]), Data()] {
            #expect(PairingCertificate.signatureValue(Data(broken)) == nil)
        }
    }

    @Test func acceptsTheRSAKeySizesTheHostAccepts() throws {
        for bits in [2048, 3072, 4096] {
            let (key, der) = try TestCertificates.rsa(bits: bits)
            let certificate = try PairingCertificate(der: der)
            #expect(certificate.signature.count == bits / 8)
            let message = Data("secret".utf8)
            let signature = try #require(SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                                               message as CFData, nil)) as Data
            #expect(certificate.verifies(signature, of: message))
            #expect(!certificate.verifies(signature, of: Data("other".utf8)))
        }
    }

    @Test func refusesOtherKeysAndUnreadableCertificates() throws {
        let der = try DeviceIdentity.generate().certificate
        for other in [try TestCertificates.rsa(bits: 1024).der, try TestCertificates.p256(), Data(0..<200),
                      der + Data([0]), Data(count: 8193)] {
            #expect(throws: PairingError.unverified) { try PairingCertificate(der: other) }
        }
    }

    @Test func refusesLengthsThatAreNotDER() throws {
        // A certificate with an RSA-2048 key is a SEQUENCE of the
        // to-be-signed SEQUENCE, the algorithm SEQUENCE and the signature
        // BIT STRING. The first two and the last have two-byte lengths.
        let der = [UInt8](try DeviceIdentity.generate().certificate)
        try #require(der.count < 0x10000 && der[0] == 0x30 && der[1] == 0x82 && der[4] == 0x30 && der[5] == 0x82)
        let body = Array(der[4...])
        let algorithm = 4 + (Int(body[2]) << 8 | Int(body[3]))
        try #require(body[algorithm] == 0x30 && body[algorithm + 1] < 0x80)
        let signature = algorithm + 2 + Int(body[algorithm + 1])
        try #require(body[signature] == 0x03 && body[signature + 1] == 0x82)
        func certificate(_ body: [UInt8]) -> Data {
            Data([0x30, 0x82, UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body)
        }
        let threeByteLength: [UInt8] = [0x83, 0]
        let encodings: [Data] = [
            // The certificate's length in three bytes, where two will do.
            Data([0x30] + threeByteLength + der[2...]),
            // The to-be-signed certificate's length in three bytes.
            certificate([0x30] + threeByteLength + body[2...]),
            // The algorithm's length in long form, where short form will do.
            certificate(Array(body[..<algorithm]) + [0x30, 0x81] + body[(algorithm + 1)...]),
            // The signature's length in three bytes.
            certificate(Array(body[..<signature]) + [0x03] + threeByteLength + body[(signature + 2)...]),
            // An indefinite length, which BER allows and DER does not.
            Data([0x30, 0x80] + body + [0, 0]),
            // Another element after the certificate.
            Data(der + [0x30, 0]),
        ]
        for encoding in encodings {
            #expect(throws: PairingError.unverified) { try PairingCertificate(der: encoding) }
        }
        #expect(try PairingCertificate(der: Data(der)).der == Data(der))
    }

    @Test func refusesACertificateLongerThanEightKilobytes() throws {
        // Readable and with a usable key: only its length is wrong. The
        // name appears twice, as subject and issuer.
        let long = try TestCertificates.rsa(bits: 2048, commonName: String(repeating: "a", count: 4096)).der
        #expect(long.count > 8192)
        #expect(throws: PairingError.unverified) { try PairingCertificate(der: long) }
        let short = try TestCertificates.rsa(bits: 2048, commonName: String(repeating: "a", count: 3500)).der
        #expect(short.count <= 8192)
        #expect(try PairingCertificate(der: short).der == short)
    }
}
