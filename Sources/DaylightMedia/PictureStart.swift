import DaylightDirect
import Foundation

/// Checks that a rebuilt picture is one, as far as its first slice.
///
/// H.264 and HEVC both put a start code, zeros and then a one, before each
/// NAL unit, whose first bytes say what it is. A picture is its slices, and
/// may have parameter sets and notes before them. The decoder checks the
/// rest.
enum PictureStart {
    private enum Unit {
        /// A piece of the picture itself. Those of a keyframe need nothing
        /// that came before it.
        case slice(isKeyframe: Bool)
        /// Something that may come before the picture's first slice.
        case preface
    }

    /// Whether `picture` starts as a picture in `codec` does, and is a
    /// keyframe only if `isKeyframe` says so.
    static func fits(_ picture: Data, isKeyframe: Bool, _ codec: VideoCodec) -> Bool {
        picture.withUnsafeBytes { bytes in
            // Zeros may lengthen a start code, but nothing else precedes it.
            guard var start = unit(in: bytes, after: 0), bytes[..<(start - 1)].allSatisfy({ $0 == 0 })
            else { return false }
            while true {
                switch kind(of: bytes[start...], codec) {
                case .slice(let keyframe): return keyframe == isKeyframe
                case .preface:
                    guard let next = unit(in: bytes, after: start) else { return false }
                    start = next
                case nil: return false
                }
            }
        }
    }

    /// Where the first NAL unit after `offset` begins, past its start code.
    private static func unit(in bytes: UnsafeRawBufferPointer, after offset: Int) -> Int? {
        var zeros = 0
        for index in offset..<bytes.count {
            switch bytes[index] {
            case 0: zeros += 1
            case 1 where zeros >= 2: return index + 1
            default: zeros = 0
            }
        }
        return nil
    }

    /// Nil for a NAL unit that isn't whole, or that a Mac doesn't send.
    private static func kind(of unit: Slice<UnsafeRawBufferPointer>, _ codec: VideoCodec) -> Unit? {
        guard unit.count > (codec == .h264 ? 1 : 2) else { return nil }
        let first = unit[unit.startIndex]
        // This bit is always clear.
        guard first & 0x80 == 0 else { return nil }
        switch codec {
        case .h264:
            return switch first & 0x1F {
            case 1: .slice(isKeyframe: false)
            case 5: .slice(isKeyframe: true)
            // Notes, parameter sets, a delimiter, two kinds of ending and filler.
            case 6...12: .preface
            default: nil
            }
        case .hevc:
            // The unit is in the only layer, and its time layer is given.
            let second = unit[unit.startIndex + 1]
            guard first & 1 == 0, second & 0xF8 == 0, second & 7 != 0 else { return nil }
            return switch first >> 1 {
            case 0...9: .slice(isKeyframe: false)
            case 16...21: .slice(isKeyframe: true)
            // Parameter sets, a delimiter, two kinds of ending, filler and notes.
            case 32...40: .preface
            default: nil
            }
        }
    }
}
