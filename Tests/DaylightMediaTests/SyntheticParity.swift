import Foundation

/// The parity a Mac adds to a block, worked out here a byte at a time from
/// the definition of the code. It shares nothing with the library that the
/// kit repairs with.
///
/// Bytes are elements of the field of 256 with the polynomial
/// x⁸ + x⁴ + x³ + x² + 1. Parity packet `j` is the sum over every data packet
/// `i` of that packet times the inverse of `(parity + i) XOR j`.
enum SyntheticParity {
    /// Two bytes multiplied in the field.
    static func product(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var (a, b, sum) = (UInt16(a), b, UInt16(0))
        while b != 0 {
            if b & 1 == 1 { sum ^= a }
            a <<= 1
            if a & 0x100 != 0 { a ^= 0x11D }
            b >>= 1
        }
        return UInt8(sum)
    }

    /// Every byte times every other.
    private static let products: [[UInt8]] = (0...255).map { a in (0...255).map { product(a, $0) } }

    /// Every byte's inverse, found by trying them all. Zero has none.
    private static let inverses: [UInt8] = products.map { UInt8($0.firstIndex(of: 1) ?? 0) }

    /// The parity packets for `data`, whose packets are all as long.
    static func packets(for data: [[UInt8]], count parity: Int) -> [[UInt8]] {
        (0..<parity).map { j in
            var sum = [UInt8](repeating: 0, count: data[0].count)
            for (i, packet) in data.enumerated() {
                let multiplied = products[Int(inverses[(parity + i) ^ j])]
                for at in sum.indices { sum[at] ^= multiplied[Int(packet[at])] }
            }
            return sum
        }
    }
}

/// The same bytes on every run, so a failure can be repeated.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(_ seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func bytes(_ count: Int) -> [UInt8] {
        (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &self) }
    }
}
