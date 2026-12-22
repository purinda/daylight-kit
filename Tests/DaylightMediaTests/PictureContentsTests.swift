import CoreMedia
import DaylightDirect
import Foundation
import Testing
@testable import DaylightMedia

@Suite struct PictureContentsTests {
    /// NAL units, each after a start code.
    private func stream(_ units: [UInt8]..., start: [UInt8] = [0, 0, 1]) -> Data {
        Data(units.flatMap { start + $0 })
    }

    /// Units as the decoder takes them: each after its length.
    private func sample(_ units: [UInt8]...) -> Data {
        Data(units.flatMap { [0, 0, 0, UInt8($0.count)] + $0 })
    }

    private func bytes(_ contents: PictureContents?) throws -> Data? {
        try contents?.sample.dataBytes()
    }

    @Test func takesAnH264PictureApart() throws {
        let picture = stream([0x09, 0xF0], [0x67, 1, 2], [0x68, 3], [0x06, 5, 6], [0x65, 7, 8, 9], [0x65, 10], [0x0C, 0xFF])
        let contents = try #require(PictureContents(picture, .h264))
        #expect(contents.isKeyframe)
        #expect(contents.sets == ParameterSets(video: nil, sequence: Data([0x67, 1, 2]), picture: Data([0x68, 3])))
        // The delimiter, the sets and the filler are left out.
        #expect(try bytes(contents) == sample([0x06, 5, 6], [0x65, 7, 8, 9], [0x65, 10]))
    }

    @Test func takesAnHEVCPictureApart() throws {
        let picture = stream([0x46, 1, 9], [0x40, 1, 1], [0x42, 1, 2], [0x44, 1, 3], [0x4E, 1, 4], [0x26, 1, 5],
                             [0x50, 1, 6])
        let contents = try #require(PictureContents(picture, .hevc))
        #expect(contents.isKeyframe)
        #expect(contents.sets == ParameterSets(video: Data([0x40, 1, 1]), sequence: Data([0x42, 1, 2]),
                                               picture: Data([0x44, 1, 3])))
        #expect(try bytes(contents) == sample([0x4E, 1, 4], [0x26, 1, 5], [0x50, 1, 6]))
    }

    @Test func takesAPictureWithNoSets() throws {
        let contents = try #require(PictureContents(stream([0x41, 7, 8]), .h264))
        #expect(!contents.isKeyframe)
        #expect(contents.sets == ParameterSets())
        #expect(try bytes(contents) == sample([0x41, 7, 8]))
        #expect(try bytes(PictureContents(stream([0x02, 1, 7]), .hevc)) == sample([0x02, 1, 7]))
    }

    /// Zeros before a start code belong to neither unit, and what looks
    /// like a start code after a three is part of a unit.
    @Test func cutsUnitsAtTheirStartCodes() throws {
        let picture = Data([0, 0, 0, 0, 1, 0x67, 1, 0, 0, 3, 1, 0, 0, 0, 1, 0x68, 2, 0, 0, 0, 0, 0, 1, 0x65, 9, 0, 0])
        let contents = try #require(PictureContents(picture, .h264))
        #expect(contents.sets.sequence == Data([0x67, 1, 0, 0, 3, 1]))
        #expect(contents.sets.picture == Data([0x68, 2]))
        #expect(try bytes(contents) == sample([0x65, 9]))
        // Nor does it matter where the bytes begin in memory.
        let moved = try #require(PictureContents((Data([1, 2, 3]) + picture).dropFirst(3), .h264))
        #expect(moved.sets == contents.sets)
        #expect(try bytes(moved) == sample([0x65, 9]))
    }

    @Test func keepsTheLastSetOfEachKind() throws {
        let contents = try #require(PictureContents(stream([0x67, 1], [0x68, 2], [0x67, 3], [0x65, 9]), .h264))
        #expect(contents.sets == ParameterSets(video: nil, sequence: Data([0x67, 3]), picture: Data([0x68, 2])))
    }

    @Test func takesSetsUpToTheLongest() throws {
        let longest = [0x67] + [UInt8](repeating: 7, count: ParameterSets.longest - 1)
        #expect(PictureContents(stream(longest, [0x65, 9]), .h264)?.sets.sequence == Data(longest))
        #expect(PictureContents(stream(longest + [7], [0x65, 9]), .h264) == nil)
    }

    @Test func takesAsManyUnitsAsAPictureMayHave() {
        let slices = [UInt8]([0, 0, 1, 0x41, 9])
        let most = Data((0..<PictureContents.mostUnits).flatMap { _ in slices })
        #expect(PictureContents(most, .h264) != nil)
        #expect(PictureContents(most + slices, .h264) == nil)
    }

    @Test(arguments: [
        ([], .h264), ([0, 0, 1], .h264), ([0x41, 9, 9, 9], .h264),
        ([9, 0, 0, 1, 0x41, 9], .h264),                        // Something before it.
        ([0, 0, 1, 0x67, 1, 0, 0, 1, 0x68, 2], .h264),         // No slice.
        ([0, 0, 1, 0x06, 5, 0, 0, 1, 0x09, 0xF0], .h264),
        ([0, 0, 1, 0x41, 9, 0, 0, 1, 0x65, 9], .h264),         // Part of a keyframe, and part of none.
        ([0, 0, 1, 0x65, 9, 0, 0, 1, 0x41, 9], .h264),
        ([0, 0, 1, 0x65, 9, 0, 0, 1, 0x67, 1], .h264),         // A set after the picture has begun.
        ([0, 0, 1, 0x41, 9, 0, 0, 1, 0x68, 1], .h264),
        ([0, 0, 1, 0x41, 9, 0, 0, 1, 0x42, 9], .h264),         // A unit a Mac doesn't send.
        ([0, 0, 1, 0x41, 9, 0, 0, 1, 0xC1, 9], .h264),         // The bit that is always clear.
        ([0, 0, 1, 0x41, 9, 0, 0, 1, 0x41], .h264),            // Nothing in it.
        ([0, 0, 1, 0x41, 9, 0, 0, 1, 0, 0, 1, 0x41, 9], .h264),
        ([0, 0, 1, 0x41, 9, 0, 0, 1], .h264),
        ([0, 0, 1, 0x26, 1, 9, 0, 0, 1, 0x02, 1, 9], .hevc),   // Part of a keyframe, and part of none.
        ([0, 0, 1, 0x26, 1, 9, 0, 0, 1, 0x40, 1, 9], .hevc),   // A set after the picture has begun.
        ([0, 0, 1, 0x26, 1, 9, 0, 0, 1, 0x26, 1], .hevc),      // Nothing in it.
        ([0, 0, 1, 0x26, 1, 9, 0, 0, 1, 0x27, 1, 9], .hevc),   // Another layer.
        ([0, 0, 1, 0x26, 1, 9, 0, 0, 1, 0x26, 0, 9], .hevc),   // No time layer.
        ([0, 0, 1, 0x26, 1, 9, 0, 0, 1, 0x14, 1, 9], .hevc),   // Kept for later versions.
        ([0, 0, 1, 0x65, 9, 9], .hevc),                        // An H.264 slice.
    ] as [([UInt8], VideoCodec)]) func refusesWhatIsNoPicture(_ bytes: [UInt8], _ codec: VideoCodec) {
        #expect(PictureContents(Data(bytes), codec) == nil)
    }

    @Test func keepsTheNewerOfTwoSets() {
        var sets = ParameterSets(video: Data([1]), sequence: Data([2]), picture: Data([3]))
        sets.take(ParameterSets(video: nil, sequence: Data([4]), picture: nil))
        #expect(sets == ParameterSets(video: Data([1]), sequence: Data([4]), picture: Data([3])))
        sets.take(ParameterSets())
        #expect(sets == ParameterSets(video: Data([1]), sequence: Data([4]), picture: Data([3])))
    }

    /// Sets that are missing, or that aren't ones, describe nothing.
    @Test func describesNothingWithoutEverySet() {
        let made = Data([0x67, 1, 2, 3])
        #expect(ParameterSets(video: nil, sequence: made, picture: nil).format(.h264) == nil)
        #expect(ParameterSets(video: nil, sequence: nil, picture: made).format(.h264) == nil)
        #expect(ParameterSets(video: nil, sequence: made, picture: made).format(.hevc) == nil)
        #expect(ParameterSets(video: made, sequence: made, picture: made).format(.hevc) == nil)
    }
}
