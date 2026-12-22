import CoreMedia
import DaylightDirect
import Foundation

/// The sets that say how a stream's pictures are to be decoded. A keyframe
/// brings them, and they hold until another brings different ones.
struct ParameterSets: Equatable {
    /// The longest a set can be for a decoder to be told of it.
    static let longest = Int(UInt16.max)

    /// HEVC's video parameter set. H.264 has none.
    var video: Data?
    var sequence: Data?
    var picture: Data?

    subscript(set: NALUnits.ParameterSet) -> Data? {
        get {
            switch set {
            case .video: video
            case .sequence: sequence
            case .picture: picture
            }
        }
        set {
            switch set {
            case .video: video = newValue
            case .sequence: sequence = newValue
            case .picture: picture = newValue
            }
        }
    }

    /// Replaces each set that `newer` has.
    mutating func take(_ newer: ParameterSets) {
        video = newer.video ?? video
        sequence = newer.sequence ?? sequence
        picture = newer.picture ?? picture
    }

    /// What a decoder is set up with, or nil if a set is missing or isn't
    /// one.
    func format(_ codec: VideoCodec) -> CMVideoFormatDescription? {
        switch codec {
        case .h264:
            guard let sequence, let picture else { return nil }
            return try? CMVideoFormatDescription(h264ParameterSets: [sequence, picture])
        case .hevc:
            guard let video, let sequence, let picture else { return nil }
            return try? CMVideoFormatDescription(hevcParameterSets: [video, sequence, picture])
        }
    }
}

/// A whole picture, taken apart as the system's decoder wants it: the
/// parameter sets it brought, apart from its slices and notes, which each
/// follow their length in four bytes rather than a start code.
struct PictureContents {
    /// The most NAL units in a picture.
    static let mostUnits = 4096

    /// The sets the picture brought, each the last of its kind.
    let sets: ParameterSets
    let isKeyframe: Bool
    let sample: CMBlockBuffer

    /// Nil for what isn't a picture in `codec`: one with a unit a Mac
    /// doesn't send, with no slice, with slices of a keyframe and of another
    /// picture together, or with a parameter set after a slice.
    init?(_ picture: Data, _ codec: VideoCodec) {
        var sets = ParameterSets()
        var isKeyframe: Bool?
        let sample: CMBlockBuffer? = picture.withUnsafeBytes { bytes in
            // Zeros may lengthen a start code, but nothing else precedes it.
            guard var start = NALUnits.start(in: bytes, after: 0), bytes[..<(start - 1)].allSatisfy({ $0 == 0 })
            else { return nil }
            var kept: [Range<Int>] = []
            var count = 0
            while true {
                let (unit, next) = NALUnits.unit(in: bytes, at: start)
                count += 1
                guard count <= Self.mostUnits, let kind = NALUnits.kind(of: bytes[unit], codec) else { return nil }
                switch kind {
                case .parameters(let set):
                    guard isKeyframe == nil, unit.count <= ParameterSets.longest else { return nil }
                    sets[set] = Data(bytes[unit])
                case .slice(let keyframe):
                    guard isKeyframe ?? keyframe == keyframe else { return nil }
                    isKeyframe = keyframe
                    kept.append(unit)
                case .note: kept.append(unit)
                case .padding: break
                }
                guard let next else { break }
                start = next
            }
            guard isKeyframe != nil else { return nil }
            return Self.sample(of: kept, in: bytes)
        }
        guard let sample, let isKeyframe else { return nil }
        self.sets = sets
        self.isKeyframe = isKeyframe
        self.sample = sample
    }

    /// Copies `units`, each after its length. Core Media owns the copy, so
    /// it lasts for as long as the decoder reads it.
    private static func sample(of units: [Range<Int>], in bytes: UnsafeRawBufferPointer) -> CMBlockBuffer? {
        let length = units.reduce(0) { $0 + 4 + $1.count }
        guard let sample = try? CMBlockBuffer(length: length, flags: .assureMemoryNow) else { return nil }
        let copied: Void? = try? sample.withUnsafeMutableBytes { copy in
            var offset = 0
            for unit in units {
                copy.storeBytes(of: UInt32(unit.count).bigEndian, toByteOffset: offset, as: UInt32.self)
                copy[(offset + 4)..<(offset + 4 + unit.count)].copyBytes(from: bytes[unit])
                offset += 4 + unit.count
            }
        }
        return copied == nil ? nil : sample
    }
}
