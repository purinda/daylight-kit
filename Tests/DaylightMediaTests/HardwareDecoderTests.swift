import CoreMedia
import CoreVideo
import DaylightDirect
import Foundation
import os
import Testing
import VideoToolbox
@testable import DaylightMedia

/// The system's decoder, given pictures that the system's encoder made.
@Suite(.timeLimit(.minutes(1))) struct HardwareDecoderTests {
    /// Compresses pictures and numbers them as a Mac does.
    private struct Source {
        private var encoder: SyntheticEncoder
        private var number: UInt32 = 1
        private var index = 0

        init(_ codec: VideoCodec, width: Int = 640, height: Int = 360) async throws {
            encoder = try await SyntheticEncoder(codec, width: width, height: height)
        }

        /// The next picture, and the grey it is.
        mutating func next(isKeyframe: Bool = false) async throws -> (picture: EncodedPicture, shade: Int) {
            defer {
                number &+= 1
                index += 1
            }
            let shade = SyntheticEncoder.shade(index)
            let bytes = try await encoder.picture(shade: shade, isKeyframe: isKeyframe)
            return (EncodedPicture(bytes: bytes, number: number, isKeyframe: isKeyframe, ticks: number &* 1500),
                    Int(shade))
        }

        /// A keyframe and then `count` pictures that follow it.
        mutating func run(_ count: Int) async throws -> [(picture: EncodedPicture, shade: Int)] {
            var pictures = [try await next(isKeyframe: true)]
            for _ in 0..<count { pictures.append(try await next()) }
            return pictures
        }
    }

    /// Gives a decoder pictures all at once, and returns its answers in the
    /// order they came.
    private func decode(_ decoder: HardwareDecoder, _ pictures: [EncodedPicture]) async -> [DecodedPicture?] {
        let (answers, answering) = AsyncStream.makeStream(of: DecodedPicture?.self)
        for picture in pictures { decoder.decode(picture) { answering.yield($0) } }
        return await answers.prefix(pictures.count).reduce(into: []) { $0.append($1) }
    }

    private func decode(_ decoder: HardwareDecoder, _ picture: EncodedPicture) async -> DecodedPicture? {
        await decode(decoder, [picture])[0]
    }

    /// Whether `answer` is the picture that was given, within what
    /// compressing it changes.
    private func isPicture(_ answer: DecodedPicture?, _ given: (picture: EncodedPicture, shade: Int),
                           width: Int = 640, height: Int = 360) -> Bool {
        guard let answer, let shade = try? SyntheticEncoder.shade(of: answer.pixels) else { return false }
        return answer.number == given.picture.number && answer.ticks == given.picture.ticks
            && CVPixelBufferGetWidth(answer.pixels) == width && CVPixelBufferGetHeight(answer.pixels) == height
            && abs(shade - given.shade) <= 3
    }

    @Test(arguments: VideoCodec.allCases) func decodesPicturesInTheOrderGiven(_ codec: VideoCodec) async throws {
        var source = try await Source(codec)
        let given = try await source.run(30)
        let decoder = HardwareDecoder(codec: codec)
        let answers = await decode(decoder, given.map(\.picture))
        for (answer, given) in zip(answers, given) { #expect(isPicture(answer, given)) }
        #expect(decoder.usesHardware == HardwareDecoding.supports(codec))
    }

    @Test(arguments: VideoCodec.allCases) func waitsForAKeyframe(_ codec: VideoCodec) async throws {
        var source = try await Source(codec)
        let given = try await source.run(2)
        let decoder = HardwareDecoder(codec: codec)
        #expect(await decode(decoder, given[1].picture) == nil)
        #expect(await decode(decoder, given[2].picture) == nil)
        #expect(isPicture(await decode(decoder, given[0].picture), given[0]))
        #expect(isPicture(await decode(decoder, given[1].picture), given[1]))
    }

    /// A Mac's pictures can change size, or anything else that their
    /// parameter sets say, at a keyframe.
    @Test(arguments: VideoCodec.allCases) func setsItselfUpAgainWhenThePicturesChange(_ codec: VideoCodec) async throws {
        var small = try await Source(codec), large = try await Source(codec, width: 1280, height: 720)
        let before = try await small.run(5), changed = try await large.run(5), back = try await small.run(5)
        let decoder = HardwareDecoder(codec: codec)
        // All at once, so some of each kind are still being decoded when
        // the next kind comes.
        let answers = await decode(decoder, (before + changed + back).map(\.picture))
        for (answer, given) in zip(answers[..<6], before) { #expect(isPicture(answer, given)) }
        for (answer, given) in zip(answers[6..<12], changed) { #expect(isPicture(answer, given, width: 1280, height: 720)) }
        for (answer, given) in zip(answers[12...], back) { #expect(isPicture(answer, given)) }
    }

    /// Only a keyframe sets the decoder up, whatever a picture brings.
    @Test(arguments: VideoCodec.allCases) func refusesOtherPicturesThatChange(_ codec: VideoCodec) async throws {
        var small = try await Source(codec), large = try await Source(codec, width: 1280, height: 720)
        let before = try await small.run(2), changed = try await large.run(1)
        let decoder = HardwareDecoder(codec: codec)
        _ = await decode(decoder, before.map(\.picture))
        // The sets of one kind of picture, before a picture of another kind that isn't a keyframe.
        let sets = try #require(PictureContents(changed[0].picture.bytes, codec)).sets
        let start = Data([0, 0, 0, 1])
        let bytes = [sets.video, sets.sequence, sets.picture].compactMap(\.self).reduce(Data()) { $0 + start + $1 }
            + changed[1].picture.bytes
        let picture = EncodedPicture(bytes: bytes, number: 4, isKeyframe: false, ticks: 0)
        #expect(await decode(decoder, picture) == nil)
        #expect(isPicture(await decode(decoder, changed[0].picture), changed[0], width: 1280, height: 720))
    }

    @Test(arguments: VideoCodec.allCases) func refusesPicturesLargerThanALaunchAllows(_ codec: VideoCodec) async throws {
        var source = try await Source(codec)
        let given = try await source.run(0)
        #expect(await decode(HardwareDecoder(codec: codec, sides: 2...639), given[0].picture) == nil)
        #expect(await decode(HardwareDecoder(codec: codec, sides: 2...359), given[0].picture) == nil)
        #expect(await decode(HardwareDecoder(codec: codec, sides: 641...4096), given[0].picture) == nil)
        #expect(isPicture(await decode(HardwareDecoder(codec: codec, sides: 360...640), given[0].picture), given[0]))
    }

    /// What the decoder is told to do once it has failed.
    @Test(arguments: VideoCodec.allCases) func isSetUpAgainAfterAPictureItCannotDecode(_ codec: VideoCodec) async throws {
        var source = try await Source(codec)
        let given = try await source.run(3) + source.run(1)
        let decoder = HardwareDecoder(codec: codec)
        for given in given[..<2] { #expect(isPicture(await decode(decoder, given.picture), given)) }
        // Half of a picture, which no decoder makes anything of.
        let half = given[2].picture
        #expect(await decode(decoder, EncodedPicture(bytes: half.bytes.prefix(half.bytes.count / 2), number: half.number,
                                                     isKeyframe: false, ticks: half.ticks)) == nil)
        decoder.reset()
        #expect(decoder.session == nil)
        // The one after it needs it, and so can't be decoded either.
        #expect(await decode(decoder, given[3].picture) == nil)
        for given in given[4...] { #expect(isPicture(await decode(decoder, given.picture), given)) }
    }

    /// iOS takes the hardware from an app in the background. What was
    /// asked of the decoder then fails, as does all it is asked afterwards.
    @Test(arguments: VideoCodec.allCases) func isSetUpAgainAfterTheSystemTakesItAway(_ codec: VideoCodec) async throws {
        var source = try await Source(codec)
        let given = try await source.run(2) + source.run(1)
        let decoder = HardwareDecoder(codec: codec)
        #expect(isPicture(await decode(decoder, given[0].picture), given[0]))
        VTDecompressionSessionInvalidate(try #require(decoder.session))
        #expect(await decode(decoder, given[1].picture) == nil)
        #expect(await decode(decoder, given[2].picture) == nil)
        decoder.reset()
        for given in given[3...] { #expect(isPicture(await decode(decoder, given.picture), given)) }
    }

    /// A keyframe needn't repeat the sets that an earlier one brought.
    @Test(arguments: VideoCodec.allCases) func remembersAnEarlierKeyframesSets(_ codec: VideoCodec) async throws {
        var source = try await Source(codec)
        let given = try await source.run(1) + source.run(1)
        let decoder = HardwareDecoder(codec: codec)
        // The second keyframe without its sets, which are those of the first.
        let contents = try #require(PictureContents(given[2].picture.bytes, codec))
        let slices = try contents.sample.dataBytes()
        var bare = Data(), offset = 0
        while offset < slices.count {
            let length = slices[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            bare += [0, 0, 0, 1] + slices[offset + 4..<offset + 4 + length]
            offset += 4 + length
        }
        let keyframe = EncodedPicture(bytes: bare, number: given[2].picture.number, isKeyframe: true,
                                      ticks: given[2].picture.ticks)
        #expect(contents.sets.sequence != nil && PictureContents(bare, codec)?.sets == ParameterSets())
        // Nothing can be made of it before the sets are known.
        #expect(await decode(decoder, keyframe) == nil)
        for given in given[..<2] { #expect(isPicture(await decode(decoder, given.picture), given)) }
        decoder.reset()
        #expect(isPicture(await decode(decoder, keyframe), given[2]))
        #expect(isPicture(await decode(decoder, given[3].picture), given[3]))
    }

    @Test(arguments: VideoCodec.allCases) func refusesWhatIsNoPicture(_ codec: VideoCodec) async {
        let decoder = HardwareDecoder(codec: codec)
        // The form of a keyframe, but with sets and slices of made-up bytes.
        for bytes in [Data(), Data([0, 0, 1]), SyntheticVideo.picture(3000, isKeyframe: true, codec),
                      SyntheticVideo.picture(3000, isKeyframe: false, codec)] {
            #expect(await decode(decoder, EncodedPicture(bytes: bytes, number: 1, isKeyframe: true, ticks: 0)) == nil)
        }
        #expect(decoder.session == nil)
    }

    /// Whoever lets go of a decoder still hears about each picture it had.
    @Test(arguments: VideoCodec.allCases) func answersForEveryPictureWhenLetGoOf(_ codec: VideoCodec) async throws {
        var source = try await Source(codec)
        let given = try await source.run(10)
        let (answers, answering) = AsyncStream.makeStream(of: Void.self)
        do {
            let decoder = HardwareDecoder(codec: codec)
            for given in given { decoder.decode(given.picture) { _ in answering.yield() } }
        }
        #expect(await answers.prefix(given.count).reduce(0) { count, _ in count + 1 } == given.count)
    }
}
