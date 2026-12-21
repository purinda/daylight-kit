@testable import DaylightIdentity
import Foundation
import Security
import Testing

struct DeviceIdentityTests {
    private static let now = Date(timeIntervalSince1970: 1_798_000_000)

    @Test func makesACertificateTheSystemAcceptsAndTrustsAsItsOwnAnchor() throws {
        let identity = try DeviceIdentity.generate(commonName: "Daylight Client", now: Self.now)
        let certificate = try #require(SecCertificateCreateWithData(nil, identity.certificate as CFData))
        #expect(SecCertificateCopySubjectSummary(certificate) as String? == "Daylight Client")

        // Self-signed, so the signature checks out against itself as the anchor.
        var trust: SecTrust?
        #expect(SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess)
        let evaluation = try #require(trust)
        #expect(SecTrustSetAnchorCertificates(evaluation, [certificate] as CFArray) == errSecSuccess)
        #expect(SecTrustSetVerifyDate(evaluation, Self.now as CFDate) == errSecSuccess)
        var failure: CFError?
        #expect(SecTrustEvaluateWithError(evaluation, &failure), "\(String(describing: failure))")
    }

    @Test func isValidForTwentyYearsWithADayOfClockSkew() throws {
        let identity = try DeviceIdentity.generate(now: Self.now)
        let certificate = try #require(SecCertificateCreateWithData(nil, identity.certificate as CFData))
        for (date, valid) in [(Self.now.addingTimeInterval(-23 * 3600), true),
                              (Self.now.addingTimeInterval(19.9 * 365.25 * 86400), true),
                              (Self.now.addingTimeInterval(-25 * 3600), false),
                              (Self.now.addingTimeInterval(20.1 * 365.25 * 86400), false)] {
            var trust: SecTrust?
            _ = SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust)
            let evaluation = try #require(trust)
            _ = SecTrustSetAnchorCertificates(evaluation, [certificate] as CFArray)
            _ = SecTrustSetVerifyDate(evaluation, date as CFDate)
            #expect(SecTrustEvaluateWithError(evaluation, nil) == valid, "at \(date)")
        }
    }

    @Test func embedsTheKeyItWasMadeFor() throws {
        let identity = try DeviceIdentity.generate()
        let expected = try DeviceIdentity.publicKeyBytes(of: identity.privateKey.value)
        #expect(try DeviceIdentity.publicKeyBytes(certificate: identity.certificate) == expected)
    }

    @Test func makesADifferentKeyAndSerialEachTime() throws {
        let first = try DeviceIdentity.generate(now: Self.now)
        let second = try DeviceIdentity.generate(now: Self.now)
        #expect(first.certificate != second.certificate)
        #expect(try DeviceIdentity.publicKeyBytes(certificate: first.certificate)
                != DeviceIdentity.publicKeyBytes(certificate: second.certificate))
    }

    @Test func issuesACertificateForAKeyTheAppKeeps() throws {
        let key = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                                      kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
        let identity = try DeviceIdentity.issue(for: key, commonName: "Daylight Client", now: Self.now)
        #expect(try DeviceIdentity.publicKeyBytes(certificate: identity.certificate)
                == DeviceIdentity.publicKeyBytes(of: key))
        let certificate = try #require(SecCertificateCreateWithData(nil, identity.certificate as CFData))
        #expect(SecCertificateCopySubjectSummary(certificate) as String? == "Daylight Client")
        for (date, valid) in [(Self.now.addingTimeInterval(-23 * 3600), true),
                              (Self.now.addingTimeInterval(-25 * 3600), false)] {
            var trust: SecTrust?
            _ = SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust)
            let evaluation = try #require(trust)
            _ = SecTrustSetAnchorCertificates(evaluation, [certificate] as CFArray)
            _ = SecTrustSetVerifyDate(evaluation, date as CFDate)
            #expect(SecTrustEvaluateWithError(evaluation, nil) == valid, "at \(date)")
        }

        // As the app restores it: from the key's stored bytes and the
        // certificate. It signs as the identity it was issued as.
        let bytes = try #require(SecKeyCopyExternalRepresentation(key, nil) as Data?)
        let stored = try #require(SecKeyCreateWithData(bytes as CFData, [
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ] as CFDictionary, nil))
        let restored = try DeviceIdentity(privateKey: stored, certificate: identity.certificate)
        #expect(restored.nameOnMac == identity.nameOnMac)
        let secret = Data(repeating: 7, count: 16)
        #expect(SecKeyVerifySignature(try DeviceIdentity.publicKey(certificate: identity.certificate),
                                      .rsaSignatureMessagePKCS1v15SHA256, secret as CFData,
                                      try restored.pairingSignature(secret: secret) as CFData, nil))
    }

    @Test func issuesADifferentCertificateEachTimeForTheSameKey() throws {
        let key = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                                      kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
        let first = try DeviceIdentity.issue(for: key, now: Self.now)
        let second = try DeviceIdentity.issue(for: key, now: Self.now)
        // A Mac would take the second for another device.
        #expect(first.certificate != second.certificate)
    }

    @Test func refusesToIssueACertificateForAKeyOfAnotherKind() throws {
        let p256 = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                                                       kSecAttrKeySizeInBits: 256] as CFDictionary, nil))
        let rsa1024 = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                                          kSecAttrKeySizeInBits: 1024] as CFDictionary, nil))
        let rsa2048 = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA,
                                                          kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
        let publicKey = try #require(SecKeyCopyPublicKey(rsa2048))
        for key in [p256, rsa1024, publicKey] {
            #expect(throws: IdentityError.key) { try DeviceIdentity.issue(for: key, now: Self.now) }
        }
    }

    @Test func restoresOnlyAKeyWithItsOwnCertificate() throws {
        let first = try DeviceIdentity.generate()
        let second = try DeviceIdentity.generate()
        let restored = try DeviceIdentity(privateKey: first.privateKey.value, certificate: first.certificate)
        #expect(restored.certificate == first.certificate)
        #expect(throws: IdentityError.certificate) {
            try DeviceIdentity(privateKey: first.privateKey.value, certificate: second.certificate)
        }
    }

    @Test func refusesCertificatesItCannotUse() throws {
        let identity = try DeviceIdentity.generate()
        #expect(throws: IdentityError.certificate) { try DeviceIdentity.publicKey(certificate: Data()) }
        #expect(throws: IdentityError.certificate) {
            try DeviceIdentity.publicKey(certificate: identity.certificate + Data([0]))
        }
        #expect(throws: IdentityError.certificate) {
            try DeviceIdentity.publicKey(certificate: Data(repeating: 0x30, count: 8193))
        }
        let p256 = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                                                       kSecAttrKeySizeInBits: 256] as CFDictionary, nil))
        #expect(throws: IdentityError.key) {
            try DeviceIdentity(privateKey: p256, certificate: identity.certificate)
        }
    }
}

struct DeviceIdentityPairingTests {
    /// A self-signed RSA-2048 certificate made with OpenSSL, whose key was
    /// discarded. Its SHA-256 digest begins EE 71 4D C3.
    private static let fixedCertificate = Data(base64Encoded: [
        "MIIC9DCCAdygAwIBAgIUFq+3tYJ6gB+f1WcOKNr9uqNSaPQwDQYJKoZIhvcNAQELBQAwGjEYMBYGA1UEAwwPRGF5bGlnaHQg",
        "Q2xpZW50MB4XDTI2MTIyMTEyMzIyNVoXDTQ2MTIxNjEyMzIyNVowGjEYMBYGA1UEAwwPRGF5bGlnaHQgQ2xpZW50MIIBIjAN",
        "BgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEApt5iwtAfKzvmZbXS/mMOdBgkiNcGhppQ6DZDWoksBSz1raWgb0H99YzZk+pE",
        "mfFEL00UQ2h5PQLDD6wsm/zoFwAS0K0K6y3LkDpuB70GD3QCHXrp6Itwtjtl5t6xEGoa0ub8y9p2V/dmHJOcMS6UaWRa4TUZ",
        "jkHcE19deHvHFXMiOH7JO4jupTQ2KgW7YDxiuMD0w7akC6Ttj1aqEamYrIVLCSxKpzx9h/RCu+SHDX3q5gWNCaYm0tnJKX76",
        "sB/to7RP8ygEviDuBG4rzQESXDWWk8ZcmSkVFXHfJcYXSGqojLqkq2nv3vOCkBwqMFunO8dziOIu3bx50i9jakxGzQIDAQAB",
        "ozIwMDAdBgNVHQ4EFgQU66MYnYd58BcTqffmgKrfFNKZZ+IwDwYDVR0TAQH/BAUwAwEB/zANBgkqhkiG9w0BAQsFAAOCAQEA",
        "BdaHpDv/gaJBvA22FVChs8KtnyquABhhN4Thxr9L+HPkkSVFQkhrTNjRMxJq/4v12+fIR2BhmVZZZ5esfTUItsoaarI3Ck2c",
        "fkO1neOCDI+OTzql/imJij162gJapWubxn6uHgJD0aRu9DjD7dXxmy0DlcGAKeDiXgnL7cVVUdHT5Cv9SFSR9BnT9j7IfR9f",
        "L7G73xVzpyW36oJxMCVaWOe1cMaN4UICRv9e9jabKbzzwzgpirUJBiecye4sFQE1Q9K7m28VXQUSFMBwCDDTfcLlU1X+JOg8",
        "FGvjKbS3Cur815Dg0x+5uJkfihE4foNtxIH0JnEqQu/LWs88xX5+iA==",
    ].joined())!

    @Test func namesTheDeviceAsTheMacDoes() throws {
        #expect(Self.fixedCertificate.count == 760)
        #expect(DeviceIdentity.nameOnMac(certificate: Self.fixedCertificate) == "Device EE714DC3")

        let identity = try DeviceIdentity.generate()
        #expect(identity.nameOnMac == DeviceIdentity.nameOnMac(certificate: identity.certificate))
        let suffix = try #require(identity.nameOnMac.split(separator: " ").last)
        #expect(identity.nameOnMac.hasPrefix("Device ") && suffix.count == 8)
        #expect(suffix.allSatisfy { "0123456789ABCDEF".contains($0) })
    }

    @Test func signsAPairingSecretThatItsCertificateVerifies() throws {
        let identity = try DeviceIdentity.generate()
        let secret = Data(0..<16)
        let signature = try identity.pairingSignature(secret: secret)
        let key = try DeviceIdentity.publicKey(certificate: identity.certificate)
        #expect(signature.count == 256)
        #expect(SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, secret as CFData,
                                      signature as CFData, nil))
        #expect(!SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(1...16) as CFData,
                                       signature as CFData, nil))
        // PKCS #1 v1.5 is deterministic, unlike the PSS signatures for peers.
        #expect(try identity.pairingSignature(secret: secret) == signature)
    }

    @Test func signsOnlyASixteenByteSecret() throws {
        let identity = try DeviceIdentity.generate()
        for size in [0, 15, 17, 32, 64] {
            #expect(throws: IdentityError.payload, "\(size) bytes") {
                try identity.pairingSignature(secret: Data(repeating: 7, count: size))
            }
        }
    }

    @Test func joinsItsKeyAndCertificateForTLS() throws {
        let identity = try DeviceIdentity.generate()
        let tls = try identity.tlsIdentity()

        var certificate: SecCertificate?
        #expect(SecIdentityCopyCertificate(tls, &certificate) == errSecSuccess)
        #expect(try SecCertificateCopyData(#require(certificate)) as Data == identity.certificate)
        var key: SecKey?
        #expect(SecIdentityCopyPrivateKey(tls, &key) == errSecSuccess)
        #expect(try DeviceIdentity.publicKeyBytes(of: #require(key))
                == DeviceIdentity.publicKeyBytes(certificate: identity.certificate))
    }

    @Test func refusesATLSIdentityForAKeyItsCertificateDoesNotHold() throws {
        let first = try DeviceIdentity.generate()
        let second = try DeviceIdentity.generate()
        #expect(throws: IdentityError.certificate) {
            try DeviceIdentity.tlsIdentity(privateKey: first.privateKey.value, certificate: second.certificate)
        }
        #expect(throws: IdentityError.certificate) {
            try DeviceIdentity.tlsIdentity(privateKey: first.privateKey.value, certificate: Self.fixedCertificate)
        }
        #expect(throws: IdentityError.certificate) {
            try DeviceIdentity.tlsIdentity(privateKey: first.privateKey.value, certificate: Data([0x30, 0x00]))
        }
        let p256 = try #require(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                                                       kSecAttrKeySizeInBits: 256] as CFDictionary, nil))
        #expect(throws: IdentityError.key) {
            try DeviceIdentity.tlsIdentity(privateKey: p256, certificate: first.certificate)
        }
    }
}
