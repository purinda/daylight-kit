import Foundation
import Testing
@testable import DaylightMedia

@Suite(.timeLimit(.minutes(1))) struct SoundRingTests {
    private static func write(_ samples: [Float], to ring: SoundRing) -> Bool {
        samples.withUnsafeBufferPointer { ring.write($0) }
    }

    private static func read(_ frames: Int, from ring: SoundRing) -> [Float] {
        var samples = [Float](repeating: 9, count: frames * 2)
        samples.withUnsafeMutableBufferPointer { ring.read(into: $0) }
        return samples
    }

    /// Frames numbered from `first`: the number on the left, and less it on
    /// the right.
    private static func frames(_ first: Int, _ count: Int) -> [Float] {
        (first..<first + count).flatMap { [Float($0), -Float($0)] }
    }

    @Test func givesBackWhatWasWrittenAcrossItsEnd() {
        let ring = SoundRing()
        #expect(Self.write(Self.frames(0, 240), to: ring))
        _ = Self.read(120, from: ring)
        var (written, read) = (240, 120)
        while read < 3 * SoundRing.capacity {
            while written - read < 1200 {
                #expect(Self.write(Self.frames(written, 240), to: ring))
                written += 240
            }
            #expect(Self.read(511, from: ring) == Self.frames(read, 511))
            read += 511
            #expect(ring.state.buffered == written - read && ring.state.reads == 511)
        }
    }

    @Test func takesNoMoreThanFits() {
        let ring = SoundRing()
        #expect(Self.write(Self.frames(0, SoundRing.capacity), to: ring))
        #expect(!Self.write(Self.frames(0, 1), to: ring))
        #expect(ring.state.buffered == SoundRing.capacity)
        ring.clear()
        #expect(ring.state == (0, 0))
        // The most that the queue ever gives an output, with every gap that
        // it may add.
        let most = SoundQueue.mostBuffered + (SoundQueue.mostExtra + 1) * SoundFormat.packetFrames
        #expect(most <= SoundRing.capacity)
    }

    /// Into silence and out of it, nothing jumps.
    @Test func fadesWhereItRunsShort() {
        let ring = SoundRing()
        #expect(Self.read(256, from: ring).allSatisfy { $0 == 0 })
        #expect(Self.write([Float](repeating: 0.5, count: 2 * 400), to: ring))
        let begins = Self.read(256, from: ring), ends = Self.read(256, from: ring)
        let all = begins + ends
        #expect(all[0] == 0 && begins.last == 0.5 && ends[0] == 0.5 && ends.suffix(224).allSatisfy { $0 == 0 })
        for index in 2..<all.count { #expect(abs(all[index] - all[index - 2]) < 0.005) }
    }

    /// One thread writes as fast as it can and another reads. Whatever was
    /// written comes out once and in order.
    @Test func servesTwoThreadsAtOnce() async {
        let ring = SoundRing(), total = 240_000
        async let writer: Void = Task.detached {
            var written = 0
            while written < total, !Task.isCancelled {
                if Self.write(Self.frames(written, 240), to: ring) { written += 240 } else { await Task.yield() }
            }
        }.value
        let isWhole = await Task.detached {
            var (expected, isWhole) = (0, true)
            while expected < total, !Task.isCancelled {
                // Only whole reads, which aren't faded but for the first.
                guard ring.state.buffered >= 480 else {
                    await Task.yield()
                    continue
                }
                let samples = Self.read(480, from: ring)
                if expected > 0 { isWhole = isWhole && samples == Self.frames(expected, 480) }
                expected += 480
            }
            return isWhole
        }.value
        await writer
        #expect(isWhole && ring.state.buffered == 0)
    }
}
