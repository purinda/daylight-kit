import DaylightDirect
import Foundation
import Testing
@testable import DaylightMedia

/// How long the system's decoder takes over pictures as busy as a Mac's
/// desktop can be. Set `DAYLIGHT_MEASURE` to run it, on its own and built
/// for release. The simulator's decoder is not an iPhone's, so only what an
/// iPhone prints says how many pictures a second it can show.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["DAYLIGHT_MEASURE"] != nil))
struct DecodeTimeTests {
    private static let sizes = [(1920, 1080, 20_000), (2560, 1440, 30_000), (3840, 2160, 50_000)]
    private static let count = 60

    /// A keyframe and the pictures after it, each with new noise over a
    /// third of it.
    private func pictures(_ codec: VideoCodec, _ width: Int, _ height: Int,
                          kbps: Int) async throws -> [EncodedPicture] {
        let encoder = try await SyntheticEncoder(codec, width: width, height: height, kbps: kbps)
        var pictures: [EncodedPicture] = []
        for index in 0...Self.count {
            let bytes = try await encoder.picture(shade: SyntheticEncoder.shade(index), isKeyframe: index == 0,
                                                  busy: true)
            pictures.append(EncodedPicture(bytes: bytes, number: UInt32(index + 1), isKeyframe: index == 0,
                                           ticks: UInt32(index) * 1500))
        }
        return pictures
    }

    private func milliseconds(_ duration: Duration) -> String {
        String(format: "%.1f ms", duration / .milliseconds(1))
    }

    @Test(arguments: VideoCodec.allCases) func busyPictures(_ codec: VideoCodec) async throws {
        let clock = ContinuousClock()
        for (width, height, kbps) in Self.sizes {
            let pictures = try await pictures(codec, width, height, kbps: kbps)
            let size = pictures.dropFirst().reduce(0) { $0 + $1.bytes.count } / Self.count / 1000

            // One at a time: how long each takes from start to finish.
            var decoder = HardwareDecoder(codec: codec)
            var times: [Duration] = []
            for picture in pictures {
                let start = clock.now
                let decoded = await withCheckedContinuation { answer in decoder.decode(picture) { answer.resume(returning: $0) } }
                times.append(start.duration(to: clock.now))
                #expect(decoded != nil)
            }
            let setUp = times.removeFirst()
            times.sort()

            // Three at once, as the kit gives them: how many come out a
            // second.
            let kind = decoder.usesHardware ? "hardware" : "software"
            decoder = HardwareDecoder(codec: codec)
            let (answers, answering) = AsyncStream.makeStream(of: DecodedPicture?.self)
            var answer = answers.makeAsyncIterator()
            decoder.decode(pictures[0]) { answering.yield($0) }
            #expect(await answer.next()! != nil)
            var decoding = 0
            let start = clock.now
            for picture in pictures.dropFirst() {
                if decoding == DecodingQueue.mostDecoding {
                    #expect(await answer.next()! != nil)
                    decoding -= 1
                }
                decoder.decode(picture) { answering.yield($0) }
                decoding += 1
            }
            for _ in 0..<decoding { #expect(await answer.next()! != nil) }
            let rate = Double(Self.count) / (start.duration(to: clock.now) / .seconds(1))

            print("MEASURED \(codec) \(width)×\(height), \(kind), \(size) KB a picture: "
                + "one at a time median \(milliseconds(times[times.count / 2])), longest \(milliseconds(times.last!)); "
                + "the first keyframe with setting up \(milliseconds(setUp)); "
                + "three at once \(Int(rate)) a second")
        }
    }
}
