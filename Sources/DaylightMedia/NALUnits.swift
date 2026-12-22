import DaylightDirect
import Foundation

/// The NAL units that a picture is made of. H.264 and HEVC both put a start
/// code, zeros and then a one, before each unit, whose first bytes say what
/// it is.
enum NALUnits {
    /// What a unit is, as far as the kit needs to tell.
    enum Kind: Equatable {
        /// A piece of the picture itself. Those of a keyframe need nothing
        /// that came before it.
        case slice(isKeyframe: Bool)
        /// One of the sets that say how the pictures after it are to be
        /// decoded.
        case parameters(ParameterSet)
        /// A note about the picture.
        case note
        /// A delimiter, one of two kinds of ending, or filler.
        case padding
    }

    enum ParameterSet: Equatable {
        /// HEVC's video parameter set. H.264 has none.
        case video
        case sequence
        case picture
    }

    /// Where the first unit after `offset` begins, past its start code.
    static func start(in bytes: UnsafeRawBufferPointer, after offset: Int) -> Int? {
        guard let base = bytes.baseAddress else { return nil }
        var index = offset
        // Only a one can end a start code, and there are few of them.
        while index < bytes.count, let one = memchr(base + index, 1, bytes.count - index) {
            index = base.distance(to: UnsafeRawPointer(one))
            if index - offset >= 2, bytes[index - 1] == 0, bytes[index - 2] == 0 { return index + 1 }
            index += 1
        }
        return nil
    }

    /// The unit that begins at `start`, and where the one after it begins.
    /// Zeros may lengthen the start code that follows a unit, but are never
    /// its own last byte.
    static func unit(in bytes: UnsafeRawBufferPointer, at start: Int) -> (unit: Range<Int>, next: Int?) {
        let next = self.start(in: bytes, after: start)
        var end = next.map { $0 - 3 } ?? bytes.count
        while end > start, bytes[end - 1] == 0 { end -= 1 }
        return (start..<end, next)
    }

    /// Nil for a unit that isn't whole, or that a Mac doesn't send.
    static func kind(of unit: Slice<UnsafeRawBufferPointer>, _ codec: VideoCodec) -> Kind? {
        guard unit.count > (codec == .h264 ? 1 : 2) else { return nil }
        let first = unit[unit.startIndex]
        // This bit is always clear.
        guard first & 0x80 == 0 else { return nil }
        switch codec {
        case .h264:
            return switch first & 0x1F {
            case 1: .slice(isKeyframe: false)
            case 5: .slice(isKeyframe: true)
            case 6: .note
            case 7: .parameters(.sequence)
            case 8: .parameters(.picture)
            case 9...12: .padding
            default: nil
            }
        case .hevc:
            // The unit is in the only layer, and its time layer is given.
            let second = unit[unit.startIndex + 1]
            guard first & 1 == 0, second & 0xF8 == 0, second & 7 != 0 else { return nil }
            return switch first >> 1 {
            case 0...9: .slice(isKeyframe: false)
            case 16...21: .slice(isKeyframe: true)
            case 32: .parameters(.video)
            case 33: .parameters(.sequence)
            case 34: .parameters(.picture)
            case 35...38: .padding
            case 39...40: .note
            default: nil
            }
        }
    }
}
