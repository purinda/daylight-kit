import CommonCrypto
import Foundation
import Testing
@testable import DaylightPairing

/// Sixteen consecutive bytes from `first`.
private func block(_ first: UInt8) -> Data { Data((0..<16).map { first + UInt8($0) }) }

/// The known answers below were computed with Python's hashlib and the
/// OpenSSL command line (`openssl enc -aes-128-ecb -nopad`), not with the
/// kit. The certificate signature values are stand-ins of the right length.
struct PairingCryptoTests {
    private let crypto = PairingCrypto(salt: block(0x00), pin: PairingPIN("1234")!)
    private let hostSignature = Data((0..<256).map { UInt8($0 * 7 % 256) })
    private let clientSignature = Data((0..<256).map { UInt8(($0 * 13 + 5) % 256) })
    private let challengeReply = Hex.decode("e5adde93cd1dc27019bb79601580c854" + "7235b58694f8b2eed2e66a11d507a33d"
                                            + "58f1c991a85a76c2526eb7cf9453b7e7")!

    @Test func aesMatchesTheFIPS197Example() throws {
        let key = Hex.decode("000102030405060708090a0b0c0d0e0f")!
        let plain = Hex.decode("00112233445566778899aabbccddeeff")!
        let cipher = try PairingCrypto.aes(plain, key: key, operation: CCOperation(kCCEncrypt))
        #expect(Hex.encode(cipher) == "69c4e0d86a7b0430d8cdb78070b4c55a")
        #expect(try PairingCrypto.aes(cipher, key: key, operation: CCOperation(kCCDecrypt)) == plain)
    }

    @Test func derivesTheKeyFromTheSaltAndPIN() {
        #expect(Hex.encode(crypto.key) == "bad0b4f7cae08eb7c1b5acc763a8ed25")
        #expect(PairingCrypto(salt: block(0x00), pin: PairingPIN("1235")!).key != crypto.key)
        #expect(PairingCrypto(salt: block(0x01), pin: PairingPIN("1234")!).key != crypto.key)
    }

    @Test func encryptsTheClientChallenge() throws {
        #expect(Hex.encode(try crypto.clientChallenge(block(0x10))) == "5febcdc985b2baddd65925da162380eb")
    }

    @Test func readsTheHostsHashAndChallenge() throws {
        let (hash, challenge) = try crypto.challengeResponse(challengeReply)
        #expect(Hex.encode(hash) == "ae6a2606950e904bd11445e979515f6d32e8a7ccf5da3b73393c86ea1f4bfa25")
        #expect(challenge == block(0x30))
    }

    @Test func checksThatTheHostKnewThePIN() throws {
        let (hash, _) = try crypto.challengeResponse(challengeReply)
        #expect(PairingCrypto.hostKnowsPIN(hash: hash, challenge: block(0x10), certificateSignature: hostSignature,
                                           secret: block(0x20)))
        #expect(!PairingCrypto.hostKnowsPIN(hash: hash, challenge: block(0x10), certificateSignature: hostSignature,
                                            secret: block(0x21)))
        #expect(!PairingCrypto.hostKnowsPIN(hash: hash, challenge: block(0x10), certificateSignature: clientSignature,
                                            secret: block(0x20)))
        // Decrypting with another PIN's key yields a hash that cannot match.
        let other = PairingCrypto(salt: block(0x00), pin: PairingPIN("4321")!)
        let (wrong, _) = try other.challengeResponse(challengeReply)
        #expect(!PairingCrypto.hostKnowsPIN(hash: wrong, challenge: block(0x10), certificateSignature: hostSignature,
                                            secret: block(0x20)))
    }

    @Test func answersTheHostsChallenge() throws {
        let response = try crypto.serverChallengeResponse(challenge: block(0x30), certificateSignature: clientSignature,
                                                          secret: block(0x40))
        #expect(Hex.encode(response) == "788522020d63b2ae9147379a7ba4ad3d2305f5621ee8d40d02db9df61de64f8c")
    }

    @Test func refusesValuesOfTheWrongSize() throws {
        #expect(throws: PairingError.failed) { try crypto.clientChallenge(Data(count: 15)) }
        // The host's reply is the only value from outside.
        #expect(throws: PairingError.unverified) { try crypto.challengeResponse(Data(count: 32)) }
        #expect(throws: PairingError.unverified) { try crypto.challengeResponse(Data(count: 64)) }
        #expect(throws: PairingError.failed) {
            try crypto.serverChallengeResponse(challenge: Data(count: 15), certificateSignature: clientSignature,
                                               secret: block(0x40))
        }
        #expect(throws: PairingError.failed) {
            try crypto.serverChallengeResponse(challenge: block(0x30), certificateSignature: Data(),
                                               secret: block(0x40))
        }
        #expect(throws: PairingError.failed) {
            try PairingCrypto.aes(Data(count: 17), key: crypto.key, operation: CCOperation(kCCEncrypt))
        }
        #expect(!PairingCrypto.equal(Data([1, 2]), Data([1, 2, 3])))
    }
}

struct PairingPINTests {
    @Test func acceptsOnlyFourASCIIDigits() {
        #expect(PairingPIN("0123")?.digits == "0123")
        for text in ["123", "12345", "12a4", "１２３４", "12 4", "-123", ""] {
            #expect(PairingPIN(text) == nil)
        }
    }

    @Test func drawsFourDigitsAndKeepsThemOutOfDescriptions() throws {
        for _ in 0..<200 {
            let pin = try PairingPIN.random()
            #expect(PairingPIN(pin.digits) == pin)
            #expect("\(pin)" == "PairingPIN(••••)")
            #expect(String(reflecting: pin) == "PairingPIN(••••)")
        }
    }
}

struct HexTests {
    @Test func encodesInLowerCaseAndDecodesEitherCase() {
        #expect(Hex.encode(Data([0x00, 0xAB, 0x7F, 0xFF])) == "00ab7fff")
        #expect(Hex.decode("00aB7fFF") == Data([0x00, 0xAB, 0x7F, 0xFF]))
        #expect(Hex.decode("") == Data())
        for text in ["0", "abc", "0g", "+1", "é0"] {
            #expect(Hex.decode(text) == nil)
        }
    }
}
