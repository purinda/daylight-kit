import CNanors
import Foundation

/// Rebuilds the data packets a block lost from its parity packets.
///
/// The Mac adds the parity with a Reed–Solomon code over bytes, so as many
/// packets as a block has data, whichever they are, give back all its data.
/// The code is that of nanors, the library the Mac uses, built with the
/// matrix that GameStream defines.
enum Parity {
    /// The most packets, data and parity together, that the code covers.
    static let longestBlock = 255

    /// nanors makes tables on its first use, which two threads must not do
    /// at once.
    private static let tables: Void = reed_solomon_init()

    /// Fills in the data packets that are missing from `packets`, which
    /// holds a block's data packets and then its parity packets, each `size`
    /// bytes long. `missing` has a byte for each of them, 1 for one that
    /// isn't there and 0 for one that is.
    ///
    /// Returns false if too few are there. The missing packets then hold
    /// nothing useful, and the others are unchanged.
    static func rebuild(_ packets: inout Data, size: Int, data: Int, parity: Int, missing: [UInt8]) -> Bool {
        let count = data + parity
        precondition(data > 0 && parity > 0 && count <= longestBlock && size > 0
                     && missing.count == count && packets.count == count * size, "Not a block nanors can take")
        _ = tables
        guard let code = reed_solomon_new(Int32(data), Int32(parity)) else { return false }
        defer { reed_solomon_release(code) }
        var marks = missing
        return packets.withUnsafeMutableBytes { bytes in
            let start = bytes.bindMemory(to: UInt8.self).baseAddress!
            var each = (0..<count).map { Optional(start + $0 * size) }
            return reed_solomon_decode(code, &each, &marks, Int32(count), Int32(size)) == 0
        }
    }
}
