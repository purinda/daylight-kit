import Foundation
import Security

/// The four-digit PIN this device shows while it pairs. The Mac's owner
/// types it into Daylight's pairing request on the Mac. Both ends derive
/// the exchange's key from it, so a host that was given another PIN cannot
/// finish the exchange.
///
/// Its description is redacted, so string interpolation never puts the
/// digits in a log. Show ``digits`` instead.
public struct PairingPIN: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The digits to show, from "0000" to "9999".
    public let digits: String

    /// A PIN drawn uniformly from the system's secure random number
    /// generator. Throws ``PairingError/failed`` if it has no random bytes.
    public static func random() throws(PairingError) -> PairingPIN {
        while true {
            let bytes = try PairingCrypto.random(2)
            // 60000 is the largest multiple of 10000 below 65536, so every
            // PIN is equally likely.
            let value = Int(bytes[0]) << 8 | Int(bytes[1])
            guard value < 60000 else { continue }
            return PairingPIN(value % 10000)
        }
    }

    /// A PIN of exactly four ASCII digits, or nil.
    init?(_ digits: String) {
        guard digits.utf8.count == 4, digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        self.digits = digits
    }

    private init(_ value: Int) {
        let text = String(value)
        digits = String(repeating: "0", count: 4 - text.count) + text
    }

    public var description: String { "PairingPIN(••••)" }
    public var debugDescription: String { description }
}
