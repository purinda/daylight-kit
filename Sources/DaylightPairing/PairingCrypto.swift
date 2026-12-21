import CommonCrypto
import CryptoKit
import Foundation
import Security

/// The arithmetic of the GameStream pairing exchange, as the Daylight host
/// does it. Every value is a fixed size, and each function checks sizes
/// itself. Random values come in as arguments, so known-answer tests can
/// check every step.
struct PairingCrypto {
    /// The AES-128 key: the first 16 bytes of SHA-256(salt ‖ PIN digits).
    let key: Data

    init(salt: Data, pin: PairingPIN) {
        precondition(salt.count == 16, "the salt is one AES block")
        key = Data(SHA256.hash(data: salt + Data(pin.digits.utf8)).prefix(16))
    }

    /// Step 2's request: the client's random challenge, encrypted.
    func clientChallenge(_ challenge: Data) throws(PairingError) -> Data {
        guard challenge.count == 16 else { throw .failed }
        return try Self.aes(challenge, key: key, operation: CCOperation(kCCEncrypt))
    }

    /// Step 2's reply, decrypted: the host's hash over the client's
    /// challenge, then the host's own challenge.
    func challengeResponse(_ reply: Data) throws(PairingError) -> (hash: Data, challenge: Data) {
        guard reply.count == 48 else { throw .unverified }
        let plain = try Self.aes(reply, key: key, operation: CCOperation(kCCDecrypt))
        return (plain.prefix(32), plain.suffix(16))
    }

    /// Step 3's request: SHA-256(host's challenge ‖ the signature value of
    /// the client's certificate ‖ the client's secret), encrypted.
    func serverChallengeResponse(challenge: Data, certificateSignature: Data,
                                 secret: Data) throws(PairingError) -> Data {
        guard challenge.count == 16, secret.count == 16, !certificateSignature.isEmpty else { throw .failed }
        return try Self.aes(Self.sha256(challenge + certificateSignature + secret), key: key,
                            operation: CCOperation(kCCEncrypt))
    }

    /// Step 3's check of the host: whether the hash it sent in step 2
    /// equals SHA-256(client's challenge ‖ the signature value of the
    /// host's certificate ‖ the secret it revealed). Only a host that used
    /// the same PIN can pass it. Takes the same time wherever the hashes
    /// differ.
    static func hostKnowsPIN(hash: Data, challenge: Data, certificateSignature: Data, secret: Data) -> Bool {
        equal(hash, sha256(challenge + certificateSignature + secret))
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func random(_ count: Int) throws(PairingError) -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw .failed }
        return bytes
    }

    /// Compares two values in time that depends only on their length.
    static func equal(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// AES-128 in ECB mode without padding. The exchange only encrypts
    /// whole blocks of random or hashed data, never structured messages.
    static func aes(_ input: Data, key: Data, operation: CCOperation) throws(PairingError) -> Data {
        guard key.count == kCCKeySizeAES128, !input.isEmpty, input.count % kCCBlockSizeAES128 == 0 else {
            throw .failed
        }
        var output = Data(count: input.count)
        var written = 0
        let status = output.withUnsafeMutableBytes { out in
            key.withUnsafeBytes { rawKey in
                input.withUnsafeBytes { rawInput in
                    CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            rawKey.baseAddress, rawKey.count, nil, rawInput.baseAddress, rawInput.count,
                            out.baseAddress, out.count, &written)
                }
            }
        }
        guard status == kCCSuccess, written == input.count else { throw .failed }
        return output
    }
}

/// Lower-case hexadecimal, as the host writes it. The host reads either case.
enum Hex {
    static func encode(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var text = [UInt8]()
        text.reserveCapacity(data.count * 2)
        for byte in data {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// The bytes of an even number of hex digits in either case, or nil.
    static func decode(_ text: String) -> Data? {
        let digits = Array(text.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var bytes = Data(capacity: digits.count / 2)
        var index = 0
        while index < digits.count {
            guard let high = value(digits[index]), let low = value(digits[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        return bytes
    }

    private static func value(_ digit: UInt8) -> UInt8? {
        switch digit {
        case 0x30...0x39: digit - 0x30
        case 0x41...0x46: digit - 0x41 + 10
        case 0x61...0x66: digit - 0x61 + 10
        default: nil
        }
    }
}
