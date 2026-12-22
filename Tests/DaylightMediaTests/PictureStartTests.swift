import DaylightDirect
import Foundation
import Testing
@testable import DaylightMedia

@Suite struct PictureStartTests {
    /// NAL units, each after a start code.
    private func stream(_ units: [UInt8]..., start: [UInt8] = [0, 0, 1]) -> Data {
        Data(units.flatMap { start + $0 })
    }

    private func fits(_ picture: Data, keyframe: Bool, _ codec: VideoCodec) -> Bool {
        // What isn't a keyframe never passes for one, nor the other way.
        let fits = PictureStart.fits(picture, isKeyframe: keyframe, codec)
        #expect(!fits || !PictureStart.fits(picture, isKeyframe: !keyframe, codec))
        // Nor does it matter where the bytes begin in memory.
        #expect(PictureStart.fits((Data([1]) + picture).dropFirst(), isKeyframe: keyframe, codec) == fits)
        return fits
    }

    @Test func acceptsPictures() {
        #expect(fits(stream([0x41, 9]), keyframe: false, .h264))
        #expect(fits(stream([0x65, 9], start: [0, 0, 0, 0, 1]), keyframe: true, .h264))
        #expect(fits(stream([0x09, 0xF0], [0x67, 1, 0, 0, 3, 1], [0x68, 2], [0x06, 5], [0x65, 9]), keyframe: true, .h264))
        #expect(fits(stream([0x02, 1, 9]), keyframe: false, .hevc))
        #expect(fits(stream([0x46, 1, 9], [0x40, 1, 9], [0x42, 1, 9], [0x44, 1, 9], [0x4E, 1, 9], [0x2A, 1, 9]),
                     keyframe: true, .hevc))
    }

    @Test func judgesByTheFirstSlice() {
        #expect(!PictureStart.fits(stream([0x65, 9]), isKeyframe: false, .h264))
        #expect(!PictureStart.fits(stream([0x67, 1], [0x41, 9]), isKeyframe: true, .h264))
        #expect(PictureStart.fits(stream([0x41, 9], [0x65, 9]), isKeyframe: false, .h264))
    }

    @Test(arguments: [
        ([], .h264), ([0, 0], .h264), ([0, 0, 1], .h264), ([0, 1, 0x41, 9], .h264), ([0x41, 9, 9, 9], .h264),
        ([9, 0, 0, 1, 0x41, 9], .h264),        // Something before it.
        ([0, 0, 1, 0x41], .h264),              // Nothing in it.
        ([0, 0, 1, 0xC1, 9], .h264),           // The bit that is always clear.
        ([0, 0, 1, 0x42, 9], .h264),           // Part of a slice, in a way a Mac doesn't cut it.
        ([0, 0, 1, 0x40, 9], .h264),
        ([0, 0, 1, 0x67, 9, 9, 9], .h264),     // No slice.
        ([0, 0, 1, 0x67, 9, 0, 0, 1], .h264),
        ([0, 0, 1, 0x02, 1], .hevc),
        ([0, 0, 1, 0x82, 1, 9], .hevc),
        ([0, 0, 1, 0x03, 1, 9], .hevc),        // Another layer.
        ([0, 0, 1, 0x02, 0x09, 9], .hevc),
        ([0, 0, 1, 0x02, 0, 9], .hevc),        // No time layer.
        ([0, 0, 1, 0x14, 1, 9], .hevc),        // Kept for later versions.
        ([0, 0, 1, 0x41, 9, 9], .hevc),        // An H.264 slice.
    ] as [([UInt8], VideoCodec)]) func refusesWhatIsNoPicture(_ bytes: [UInt8], _ codec: VideoCodec) {
        #expect(!PictureStart.fits(Data(bytes), isKeyframe: false, codec))
        #expect(!PictureStart.fits(Data(bytes), isKeyframe: true, codec))
    }
}
