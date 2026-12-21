import Foundation
import Security

/// A certificate as the pairing exchange uses it. Each end hashes its
/// certificate's signature value into its proof, which binds the proof to
/// that certificate.
struct PairingCertificate {
    let der: Data
    /// The certificate's signature value: its last field, a BIT STRING,
    /// without the unused-bits byte. The Mac reads the same bytes with
    /// `SecCertificateCopyValues`, which iOS does not have.
    let signature: Data
    let key: SecKey

    /// Accepts one DER certificate of at most 8 KiB, with nothing after it,
    /// that the system can read, holding an RSA key of 2048, 3072 or 4096
    /// bits that verifies PKCS #1 v1.5 signatures with SHA-256. These are
    /// the keys the host accepts.
    init(der: Data) throws(PairingError) {
        guard (1...8192).contains(der.count),
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecCertificateCopyKey(certificate),
              [256, 384, 512].contains(SecKeyGetBlockSize(key)),
              SecKeyIsAlgorithmSupported(key, .verify, .rsaSignatureMessagePKCS1v15SHA256),
              let signature = Self.signatureValue(der) else { throw .unverified }
        self.der = der
        self.signature = signature
        self.key = key
    }

    /// Accepts PEM as the host writes and reads it: a BEGIN line, base64
    /// lines and an END line, with any line endings.
    init(pem: Data) throws(PairingError) {
        guard pem.count <= 16 * 1024, let text = String(data: pem, encoding: .utf8) else { throw .unverified }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count >= 3, lines.first == "-----BEGIN CERTIFICATE-----",
              lines.last == "-----END CERTIFICATE-----",
              let der = Data(base64Encoded: lines.dropFirst().dropLast().joined()) else { throw .unverified }
        try self.init(der: der)
    }

    /// Whether `signature` is this certificate's key signing `message`
    /// with PKCS #1 v1.5 and SHA-256.
    func verifies(_ signature: Data, of message: Data) -> Bool {
        SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature as CFData, nil)
    }

    /// PEM with 64-character lines and a final line break.
    static func pem(_ der: Data) -> Data {
        let body = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Data("-----BEGIN CERTIFICATE-----\n\(body)\n-----END CERTIFICATE-----\n".utf8)
    }

    /// The signature value of a certificate's DER: the BIT STRING after
    /// the to-be-signed certificate and the signature algorithm. Nil if
    /// anything follows the certificate.
    static func signatureValue(_ der: Data) -> Data? {
        let bytes = [UInt8](der)
        var outer = DERReader(bytes, bytes.indices)
        guard let certificate = outer.read(tag: 0x30), outer.isAtEnd else { return nil }
        var fields = DERReader(bytes, certificate)
        guard fields.read(tag: 0x30) != nil, fields.read(tag: 0x30) != nil,
              let bits = fields.read(tag: 0x03), fields.isAtEnd,
              bits.count > 1, bytes[bits.lowerBound] == 0 else { return nil }
        return Data(bytes[(bits.lowerBound + 1)..<bits.upperBound])
    }
}

/// Reads definite-length DER elements: just enough to find a certificate's
/// signature value after the system has read the certificate.
private struct DERReader {
    private let bytes: [UInt8]
    private var index: Int
    private let end: Int

    init(_ bytes: [UInt8], _ range: Range<Int>) {
        self.bytes = bytes
        index = range.lowerBound
        end = range.upperBound
    }

    var isAtEnd: Bool { index == end }

    /// The range of the next element's content, if the element has `tag`
    /// and fits.
    mutating func read(tag: UInt8) -> Range<Int>? {
        guard end - index >= 2, bytes[index] == tag else { return nil }
        var cursor = index + 1
        let first = bytes[cursor]
        cursor += 1
        var length = Int(first)
        if first >= 0x80 {
            let count = Int(first & 0x7F)
            guard (1...4).contains(count), end - cursor >= count else { return nil }
            length = bytes[cursor..<(cursor + count)].reduce(0) { $0 << 8 | Int($1) }
            cursor += count
            guard length >= 0x80 else { return nil }
        }
        guard length <= end - cursor else { return nil }
        index = cursor + length
        return cursor..<index
    }
}
