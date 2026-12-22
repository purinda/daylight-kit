import CoreVideo
import DaylightDirect
import Foundation
import Testing
import VideoToolbox
@testable import DaylightMedia

/// A Mac's pictures from its encoder to this device's decoder: compressed
/// by the system, cut into packets, lost and found again, and decoded by the
/// system. Only the link between the two is a stand-in.
@Suite(.timeLimit(.minutes(1))) struct DesktopPicturesTests {
    private struct Desktop {
        let codec: VideoCodec
        let link = SyntheticTransport()
        let clock = SyntheticClock()
        let decoder: HardwareDecoder
        let receiver: MediaReceiver
        private let shown: AsyncStream<DecodedPicture>
        private var video = SyntheticVideo()
        private var encoder: SyntheticEncoder
        private var index = 0
        private var hasBegun = false

        init(_ codec: VideoCodec) async throws {
            self.codec = codec
            encoder = try await SyntheticEncoder(codec)
            decoder = HardwareDecoder(codec: codec)
            // A picture takes a while to compress here, which mustn't look
            // like a desktop that stopped: the tests move the clock.
            let (shown, showing) = AsyncStream.makeStream(of: DecodedPicture.self)
            self.shown = shown
            receiver = MediaReceiver(codec: codec, over: link, decoder: decoder, timing: clock.timing) {
                showing.yield($0)
            }
        }

        /// These come on the link. The desktop begins with the first.
        mutating func give(_ datagrams: [Data?]) {
            if !hasBegun { receiver.start() }
            hasBegun = true
            link.give(datagrams)
        }

        /// The Mac's pictures are this size from now on.
        mutating func resize(width: Int, height: Int) async throws {
            encoder = try await SyntheticEncoder(codec, width: width, height: height)
        }

        /// The Mac's next picture: its number, its grey, and its packets as
        /// they come on the link. `damage` alters it after it is
        /// compressed.
        mutating func picture(isKeyframe: Bool = false,
                              damage: (Data) -> Data = { $0 }) async throws -> (number: UInt32, shade: Int, datagrams: [Data?]) {
            let shade = SyntheticEncoder.shade(index)
            index += 1
            let bytes = damage(try await encoder.picture(shade: shade, isKeyframe: isKeyframe))
            let number = video.number
            return (number, Int(shade), SyntheticTransport.datagrams(video.packets(of: bytes, isKeyframe: isKeyframe)))
        }

        /// The next `count` pictures shown: each one's number, its grey and
        /// its width.
        func next(_ count: Int) async throws -> [Shown] {
            var pictures: [Shown] = []
            for await picture in shown.prefix(count) {
                pictures.append(Shown(number: picture.number, shade: try SyntheticEncoder.shade(of: picture.pixels),
                                      width: CVPixelBufferGetWidth(picture.pixels)))
            }
            return pictures
        }

        /// Whether the next thing the Mac is told is that a keyframe is
        /// needed, and that one numbered `number` or later will do.
        func asksForAKeyframe(from number: UInt32) async -> Bool {
            await link.nextMessages(1) == [MediaMessage.keyframeRequest(newest: number).bytes]
        }
    }

    private struct Shown: Equatable, CustomStringConvertible {
        let number: UInt32
        let shade: Int
        var width = 640

        /// Compressing a picture changes its grey a little.
        static func == (one: Shown, other: Shown) -> Bool {
            one.number == other.number && abs(one.shade - other.shade) <= 3 && one.width == other.width
        }

        var description: String { "picture \(number) of grey \(shade), \(width) wide" }
    }

    @Test(arguments: VideoCodec.allCases) func showsAMacsPictures(_ codec: VideoCodec) async throws {
        var desktop = try await Desktop(codec)
        var expected: [Shown] = []
        for batch in 0..<6 {
            for index in 0..<5 {
                let picture = try await desktop.picture(isKeyframe: batch % 3 == 0 && index == 0)
                expected.append(Shown(number: picture.number, shade: picture.shade))
                // The first packet of each is lost, and found from parity.
                desktop.give(Array(picture.datagrams.dropFirst()))
            }
            // No faster than they can be decoded.
            #expect(try await desktop.next(5) == Array(expected.suffix(5)))
        }
        #expect(desktop.link.sent == [])
        desktop.receiver.stop()
        #expect(await desktop.link.failed() == 0)
    }

    /// Nothing can be shown until a keyframe comes, however many pictures
    /// follow the one that was lost.
    @Test(arguments: VideoCodec.allCases) func showsNothingUntilAKeyframeComes(_ codec: VideoCodec) async throws {
        var desktop = try await Desktop(codec)
        _ = try await desktop.picture(isKeyframe: true)
        for _ in 0..<3 { desktop.give(try await desktop.picture().datagrams) }
        // The keyframe may be on its way still.
        await desktop.link.drained()
        await desktop.clock.looked()
        #expect(desktop.link.sent == [])
        desktop.clock.advance(by: .milliseconds(300))
        #expect(await desktop.asksForAKeyframe(from: 4))
        let keyframe = try await desktop.picture(isKeyframe: true), next = try await desktop.picture()
        desktop.give(keyframe.datagrams + next.datagrams)
        #expect(try await desktop.next(2) == [Shown(number: 5, shade: keyframe.shade), Shown(number: 6, shade: next.shade)])
        #expect(desktop.link.sent.count == 1)
    }

    /// A keyframe that the Mac sent of its own accord is lost with the
    /// pictures around it.
    @Test(arguments: VideoCodec.allCases) func recoversFromALostKeyframe(_ codec: VideoCodec) async throws {
        var desktop = try await Desktop(codec)
        var expected: [Shown] = []
        for index in 0..<3 {
            let picture = try await desktop.picture(isKeyframe: index == 0)
            expected.append(Shown(number: picture.number, shade: picture.shade))
            desktop.give(picture.datagrams)
        }
        #expect(try await desktop.next(3) == expected)
        _ = try await desktop.picture(isKeyframe: true)
        // Those after it could be decoded, but would show the wrong picture.
        for _ in 0..<3 { desktop.give(try await desktop.picture().datagrams) }
        #expect(await desktop.asksForAKeyframe(from: 7))
        let keyframe = try await desktop.picture(isKeyframe: true), next = try await desktop.picture()
        desktop.give(keyframe.datagrams + next.datagrams)
        #expect(try await desktop.next(2) == [Shown(number: 8, shade: keyframe.shade), Shown(number: 9, shade: next.shade)])
    }

    @Test(arguments: VideoCodec.allCases) func followsAChangeOfSizeMidStream(_ codec: VideoCodec) async throws {
        var desktop = try await Desktop(codec)
        var expected: [Shown] = []
        for (width, height) in [(640, 360), (1280, 720), (640, 360)] {
            try await desktop.resize(width: width, height: height)
            for index in 0..<4 {
                let picture = try await desktop.picture(isKeyframe: index == 0)
                expected.append(Shown(number: picture.number, shade: picture.shade, width: width))
                desktop.give(picture.datagrams)
            }
            // A keyframe that came before these were decoded would take
            // the place of those still waiting.
            #expect(try await desktop.next(4) == Array(expected.suffix(4)))
        }
        #expect(desktop.link.sent == [])
    }

    @Test(arguments: VideoCodec.allCases) func recoversWhenThePicturesCannotBeDecoded(_ codec: VideoCodec) async throws {
        var desktop = try await Desktop(codec)
        let first = try await desktop.picture(isKeyframe: true), second = try await desktop.picture()
        desktop.give(first.datagrams + second.datagrams)
        #expect(try await desktop.next(2) == [Shown(number: 1, shade: first.shade), Shown(number: 2, shade: second.shade)])
        // Half of a picture, which comes whole as far as its packets say.
        desktop.give(try await desktop.picture { $0.prefix($0.count / 2) }.datagrams)
        #expect(await desktop.asksForAKeyframe(from: 4))
        // The one after it needs it.
        desktop.give(try await desktop.picture().datagrams)
        let keyframe = try await desktop.picture(isKeyframe: true), next = try await desktop.picture()
        desktop.give(keyframe.datagrams + next.datagrams)
        #expect(try await desktop.next(2) == [Shown(number: 5, shade: keyframe.shade), Shown(number: 6, shade: next.shade)])
    }

    /// iOS takes the hardware decoder from an app in the background. The
    /// pictures go on from the next keyframe once it is back.
    @Test(arguments: VideoCodec.allCases) func recoversAfterTheSystemTakesTheDecoderAway(_ codec: VideoCodec) async throws {
        var desktop = try await Desktop(codec)
        let first = try await desktop.picture(isKeyframe: true), second = try await desktop.picture()
        desktop.give(first.datagrams + second.datagrams)
        #expect(try await desktop.next(2) == [Shown(number: 1, shade: first.shade), Shown(number: 2, shade: second.shade)])
        // Nothing is being decoded now, so nothing else touches it.
        VTDecompressionSessionInvalidate(try #require(desktop.decoder.session))
        desktop.give(try await desktop.picture().datagrams)
        #expect(await desktop.asksForAKeyframe(from: 4))
        let keyframe = try await desktop.picture(isKeyframe: true), next = try await desktop.picture()
        desktop.give(keyframe.datagrams + next.datagrams)
        #expect(try await desktop.next(2) == [Shown(number: 4, shade: keyframe.shade), Shown(number: 5, shade: next.shade)])
        desktop.receiver.stop()
        #expect(await desktop.link.failed() == 0)
    }
}
