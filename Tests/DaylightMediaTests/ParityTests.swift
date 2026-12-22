import Foundation
import Testing
@testable import DaylightMedia

@Suite struct ParityTests {
    /// A block, as the packets that arrived and marks for those that didn't.
    private struct Block {
        let data: [[UInt8]]
        let parity: [[UInt8]]

        init(data: Int, parity: Int, size: Int, seed: UInt64) {
            var random = SeededGenerator(seed)
            self.data = (0..<data).map { _ in random.bytes(size) }
            self.parity = SyntheticParity.packets(for: self.data, count: parity)
        }

        /// What repair makes of the block without the packets in `lost`, or
        /// nil if it can't. Garbage stands where they would be.
        func repaired(without lost: Set<Int>) -> [[UInt8]]? {
            let size = data[0].count
            let all = data + parity
            var packets = Data(all.enumerated().flatMap { lost.contains($0) ? [UInt8](repeating: 0xA5, count: size) : $1 })
            let missing = all.indices.map { UInt8(lost.contains($0) ? 1 : 0) }
            guard Parity.rebuild(&packets, size: size, data: data.count, parity: parity.count, missing: missing)
            else { return nil }
            return (0..<data.count).map { Array(packets[$0 * size..<($0 + 1) * size]) }
        }
    }

    /// Worked out by hand. In this field 2 × 0x8E = 3 × 0xF4 = 1, so the
    /// parity of one data byte, 1, is 0x8E and then 0xF4.
    @Test func matchesTheCodeWorkedOutByHand() {
        for (parity, lost) in [([0x8E, 0], 2), ([0, 0xF4], 1)] as [([UInt8], Int)] {
            var packets = Data([0] + parity)
            var missing: [UInt8] = [1, 0, 0]
            missing[lost] = 1
            #expect(Parity.rebuild(&packets, size: 1, data: 1, parity: 2, missing: missing))
            #expect(packets[0] == 1)
        }
        #expect(SyntheticParity.packets(for: [[1]], count: 2) == [[0x8E], [0xF4]])
    }

    /// Every way to lose packets from a small block.
    @Test func repairsAnyLossUpToTheParityAndNoneBeyondIt() {
        let block = Block(data: 5, parity: 3, size: 48, seed: 1)
        for pattern in 0..<256 {
            let lost = Set((0..<8).filter { pattern >> $0 & 1 == 1 })
            // Parity that was lost isn't needed if all the data is there.
            let canRepair = lost.count <= 3 || lost.isDisjoint(with: 0..<5)
            #expect(block.repaired(without: lost) == (canRepair ? block.data : nil))
        }
    }

    /// The shapes a Mac sends, from the smallest block to the largest, with
    /// as much lost as parity can repair, and then one packet more.
    @Test(arguments: [(1, 2), (2, 2), (10, 2), (11, 2), (100, 20), (211, 43), (212, 43)])
    func repairsTheShapesAMacSends(data: Int, parity: Int) {
        let block = Block(data: data, parity: parity, size: 1136, seed: UInt64(data))
        var random = SeededGenerator(2)
        let most = min(data, parity)
        #expect(block.repaired(without: Set(0..<most)) == block.data)
        #expect(block.repaired(without: Set(data - most..<data)) == block.data)
        for _ in 0..<4 {
            let lost = Set((0..<data + parity).shuffled(using: &random).prefix(parity))
            #expect(block.repaired(without: lost) == block.data)
        }
        #expect(block.repaired(without: Set(data - 1..<data + parity)) == nil)
    }

    /// The sizes around those the library handles sixteen and sixty-four
    /// bytes at a time.
    @Test(arguments: [1, 15, 16, 17, 63, 64, 65, 129]) func repairsPacketsOfAnyLength(_ size: Int) {
        let block = Block(data: 6, parity: 2, size: size, seed: UInt64(size))
        #expect(block.repaired(without: [1, 4]) == block.data)
    }

    @Test func repairsOnManyThreadsAtOnce() async {
        let block = Block(data: 20, parity: 4, size: 1136, seed: 3)
        await withTaskGroup(of: Bool.self) { group in
            for first in 0..<16 {
                group.addTask { block.repaired(without: Set(first..<first + 4)) == block.data }
            }
            for await repaired in group { #expect(repaired) }
        }
    }
}
