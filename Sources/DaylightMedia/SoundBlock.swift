import Foundation

/// Four packets of sound and the two of repair made from them. Any four of
/// the six give back all the sound.
///
/// Each byte of repair is the sum of the same byte of the four payloads,
/// each times its number in ``weights``. Bytes are elements of the field of
/// 256 with the polynomial x⁸ + x⁴ + x³ + x² + 1, where a sum is an exclusive
/// or. So is a difference, which leaves one or two lost payloads as the
/// answer to one or two equations. The weights are GameStream's for sound.
/// Those for pictures are others: see ``Parity``.
struct SoundBlock {
    static let packets = 4
    static let repairs = 2
    static let weights: [[UInt8]] = [[0x77, 0x40, 0x38, 0x0E], [0xC7, 0xA7, 0x0D, 0x6C]]

    private var payloads = [Data?](repeating: nil, count: packets)
    private var repair = [Data?](repeating: nil, count: repairs)

    /// Takes a payload that arrived. Returns the places in the block of any
    /// that could be rebuilt now, with their payloads.
    mutating func insert(_ payload: Data, at index: Int) -> [(index: Int, payload: Data)] {
        guard payloads[index] == nil else { return [] }
        payloads[index] = payload
        return rebuild()
    }

    /// Takes repair that arrived, as ``insert(_:at:)`` takes a payload.
    mutating func insertRepair(_ bytes: Data, at index: Int) -> [(index: Int, payload: Data)] {
        guard repair[index] == nil else { return [] }
        repair[index] = bytes
        return rebuild()
    }

    private mutating func rebuild() -> [(index: Int, payload: Data)] {
        let lost = payloads.indices.filter { payloads[$0] == nil }
        let equations = repair.indices.filter { repair[$0] != nil }
        guard !lost.isEmpty, lost.count <= equations.count else { return [] }
        let rebuilt: [Data]
        if lost.count == 1 {
            let row = equations[0]
            rebuilt = [Self.sum([(remainder(of: row), Field.inverse(Self.weights[row][lost[0]]))])]
        } else {
            let (first, second) = (remainder(of: 0), remainder(of: 1))
            let (a, b) = (Self.weights[0][lost[0]], Self.weights[0][lost[1]])
            let (c, d) = (Self.weights[1][lost[0]], Self.weights[1][lost[1]])
            // Never zero, whichever two are lost.
            let scale = Field.inverse(Field.product(a, d) ^ Field.product(b, c))
            rebuilt = [Self.sum([(first, Field.product(d, scale)), (second, Field.product(b, scale))]),
                       Self.sum([(first, Field.product(c, scale)), (second, Field.product(a, scale))])]
        }
        for (index, payload) in zip(lost, rebuilt) { payloads[index] = payload }
        return Array(zip(lost, rebuilt)).map { (index: $0, payload: $1) }
    }

    /// What is left of a packet of repair without the payloads that are
    /// there.
    private func remainder(of row: Int) -> Data {
        Self.sum([(repair[row]!, 1)] + payloads.enumerated().compactMap { index, payload in
            payload.map { ($0, Self.weights[row][index]) }
        })
    }

    private static func sum(_ terms: [(bytes: Data, weight: UInt8)]) -> Data {
        var sum = [UInt8](repeating: 0, count: SoundPacket.payloadSize)
        for (bytes, weight) in terms {
            for (index, byte) in bytes.enumerated() { sum[index] ^= Field.product(byte, weight) }
        }
        return Data(sum)
    }

    /// Products in the field, by way of powers of 2, which reach every
    /// element but zero.
    private enum Field {
        private static let powers: [UInt8] = {
            var (powers, power) = ([UInt8](), 1)
            for _ in 0..<255 {
                powers.append(UInt8(power))
                power <<= 1
                if power > 255 { power ^= 0x11D }
            }
            return powers
        }()

        private static let exponents: [Int] = {
            var exponents = [Int](repeating: 0, count: 256)
            for (exponent, power) in powers.enumerated() { exponents[Int(power)] = exponent }
            return exponents
        }()

        static func product(_ a: UInt8, _ b: UInt8) -> UInt8 {
            guard a != 0, b != 0 else { return 0 }
            return powers[(exponents[Int(a)] + exponents[Int(b)]) % 255]
        }

        static func inverse(_ a: UInt8) -> UInt8 {
            precondition(a != 0, "Zero has no inverse")
            return powers[(255 - exponents[Int(a)]) % 255]
        }
    }
}
