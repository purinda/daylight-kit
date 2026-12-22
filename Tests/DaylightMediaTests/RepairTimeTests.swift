import DaylightDirect
import Foundation
import Testing
@testable import DaylightMedia

/// How long the most work that loss can make takes. Set `DAYLIGHT_MEASURE`
/// to run it, on its own and built for release.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DAYLIGHT_MEASURE"] != nil))
struct RepairTimeTests {
    private func measure(_ name: String, _ rounds: Int = 200, _ body: () throws -> Duration) rethrows {
        let times = try (0..<rounds).map { _ in try body() / .milliseconds(1) }.sorted()
        func shown(_ part: Double) -> String { String(format: "%.3f ms", times[Int(Double(times.count - 1) * part)]) }
        print("MEASURED \(name): median \(shown(0.5)), 99th percentile \(shown(0.99)), longest \(shown(1))")
    }

    /// The largest block with parity, which has lost as much as it has.
    @Test func largestBlock() {
        var random = SeededGenerator(1)
        let data = (0..<212).map { _ in random.bytes(VideoPacket.size) }
        let whole = Data((data + SyntheticParity.packets(for: data, count: 43)).flatMap(\.self))
        for (name, lost) in [("first 43", 0..<43), ("last 43", 169..<212)] {
            let missing = (0..<255).map { UInt8(lost.contains($0) ? 1 : 0) }
            var damaged = whole
            damaged.resetBytes(in: lost.lowerBound * VideoPacket.size..<lost.upperBound * VideoPacket.size)
            measure("repair of the largest block without its \(name) packets") {
                var packets = damaged
                packets[0] ^= 0 // Its own copy, made before the clock starts.
                let time = ContinuousClock().measure {
                    #expect(Parity.rebuild(&packets, size: VideoPacket.size, data: 212, parity: 43, missing: missing))
                }
                #expect(packets.prefix(212 * VideoPacket.size) == whole.prefix(212 * VideoPacket.size))
                return time
            }
        }
    }

    /// Whole pictures, from their first packet to the last.
    @Test func largestPictures() throws {
        for (name, count, lost) in [("largest picture with parity, nothing lost", 848, 0),
                                    ("largest picture with parity, 43 lost from each block", 848, 43),
                                    ("4K keyframe of 1.9 MB, which has no parity", 1720, 0),
                                    ("largest picture", 4 * 1023, 0)] {
            var video = SyntheticVideo()
            let bytes = SyntheticVideo.picture(count * 1104 - 8, isKeyframe: true)
            let packets = video.packets(of: bytes, isKeyframe: true).flatMap { $0.dropFirst(lost) }
            var slowest = Duration.zero
            try measure(name, 50) {
                var stream = PictureStream(codec: .h264), pictures: [EncodedPicture] = []
                let clock = ContinuousClock(), start = clock.now
                for packet in packets {
                    let before = clock.now
                    pictures += try stream.receive(packet)
                    slowest = max(slowest, before.duration(to: clock.now))
                }
                let time = start.duration(to: clock.now)
                #expect(pictures.map(\.bytes) == [bytes])
                return time
            }
            print("MEASURED   its slowest packet: \(String(format: "%.3f ms", slowest / .milliseconds(1)))")
        }
    }
}
