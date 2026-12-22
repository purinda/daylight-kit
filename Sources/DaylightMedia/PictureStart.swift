import DaylightDirect
import Foundation

/// Checks that a rebuilt picture is one, as far as its first slice.
///
/// A picture is its slices, and may have parameter sets and notes before
/// them. The decoder checks the rest.
enum PictureStart {
    /// Whether `picture` starts as a picture in `codec` does, and is a
    /// keyframe only if `isKeyframe` says so.
    static func fits(_ picture: Data, isKeyframe: Bool, _ codec: VideoCodec) -> Bool {
        picture.withUnsafeBytes { bytes in
            // Zeros may lengthen a start code, but nothing else precedes it.
            guard var start = NALUnits.start(in: bytes, after: 0), bytes[..<(start - 1)].allSatisfy({ $0 == 0 })
            else { return false }
            while true {
                switch NALUnits.kind(of: bytes[start...], codec) {
                case .slice(let keyframe): return keyframe == isKeyframe
                case .parameters, .note, .padding:
                    guard let next = NALUnits.start(in: bytes, after: start) else { return false }
                    start = next
                case nil: return false
                }
            }
        }
    }
}
