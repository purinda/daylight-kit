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
