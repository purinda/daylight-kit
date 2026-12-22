import CoreMedia
import CoreVideo
import DaylightDirect
import Foundation
import os
import VideoToolbox

/// A picture of the desktop that can be shown.
public struct DecodedPicture: @unchecked Sendable {
    /// Its pixels. They are the decoder's: read them and keep them for as
    /// long as they are needed, but never write to them. They are in
    /// whatever form suits the hardware, which may be one that only the
    /// system's own layers and converters can read.
    public let pixels: CVPixelBuffer
    /// Its number, one more than that of the picture before. It wraps.
    public let number: UInt32
    /// When it was taken, by the Mac's clock.
    public let ticks: UInt32
}

/// What decodes pictures: the system's decoder, or a stand-in for it in
/// tests. One queue uses it.
protocol PictureDecoder: AnyObject, Sendable {
    /// Decodes a picture, which follows the last one given unless it is a
    /// keyframe. `done` is called once, on any thread and perhaps before
    /// this returns: with the picture, or with nil if it can't be decoded.
    /// Nothing can be decoded after that until a keyframe.
    func decode(_ picture: EncodedPicture, done: @escaping @Sendable (DecodedPicture?) -> Void)

    /// Lets go of the decoder, and of every picture it still has. The next
    /// keyframe sets it up again.
    func reset()
}

/// Which codecs this device decodes in hardware.
public enum HardwareDecoding {
    /// Whether the device has a hardware decoder for `codec`. Ask a Mac for
    /// HEVC only where it has: see ``LaunchRequest/allowsHEVC``.
    public static func supports(_ codec: VideoCodec) -> Bool {
        VTIsHardwareDecodeSupported(codec.type)
    }
}

extension VideoCodec {
    var type: CMVideoCodecType {
        switch self {
        case .h264: kCMVideoCodecType_H264
        case .hevc: kCMVideoCodecType_HEVC
        }
    }
}

/// The system's decoder, which uses the device's hardware where it can.
///
/// It is set up by a keyframe, from the parameter sets that the keyframe
/// brings, and again whenever a picture brings different ones. It decodes
/// several pictures at once, since the hardware works on them in stages, and
/// answers for them in the order they were given.
final class HardwareDecoder: PictureDecoder, @unchecked Sendable {
    private let codec: VideoCodec
    private let sides: ClosedRange<Int>
    // The rest belongs to the queue that uses the decoder.
    private var sets = ParameterSets()
    private var format: CMVideoFormatDescription?
    private(set) var session: VTDecompressionSession?
    /// Whether the decoder that was last set up uses hardware.
    private(set) var usesHardware = false

    /// Pictures whose width or height is outside `sides` are refused, so
    /// that a Mac can't have this device decode larger ones than a launch
    /// allows.
    init(codec: VideoCodec, sides: ClosedRange<Int> = VideoLimits.side) {
        self.codec = codec
        self.sides = sides
    }

    deinit { reset() }

    func decode(_ picture: EncodedPicture, done: @escaping @Sendable (DecodedPicture?) -> Void) {
        guard let contents = PictureContents(picture.bytes, codec), prepare(for: contents), let session, let format,
              let sample = try? CMSampleBuffer(dataBuffer: contents.sample, formatDescription: format, numSamples: 1,
                                               sampleTimings: [], sampleSizes: [contents.sample.dataLength])
        else { return done(nil) }
        // The system may answer and also fail the call, or do neither.
        let answer = Once(done)
        let (number, ticks) = (picture.number, picture.ticks)
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression, ._1xRealTimePlayback],
            infoFlagsOut: nil
        ) { status, flags, pixels, _, _ in
            guard status == noErr, !flags.contains(.frameDropped), let pixels else { return answer(nil) }
            answer(DecodedPicture(pixels: pixels, number: number, ticks: ticks))
        }
        if status != noErr { answer(nil) }
    }

    func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }

    /// Makes the decoder ready for a picture. Returns false if it can't be:
    /// only a keyframe that brings its sets, or follows one that did, can
    /// set it up.
    private func prepare(for contents: PictureContents) -> Bool {
        var sets = self.sets
        sets.take(contents.sets)
        if sets != self.sets {
            // The pictures from here on are of another kind. Those already
            // given are finished first, as they would be lost otherwise.
            if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
            reset()
            self.sets = sets
        }
        guard session == nil else { return true }
        guard contents.isKeyframe, let format = sets.format(codec) else { return false }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        guard sides.contains(Int(size.width)), sides.contains(Int(size.height)) else { return false }

        let specification = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
        // What shows the pictures takes them without a copy.
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                          kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
                                           decoderSpecification: specification, imageBufferAttributes: attributes,
                                           outputCallback: nil, decompressionSessionOut: &session) == noErr,
              let session else { return false }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        var hardware: Unmanaged<CFTypeRef>?
        withUnsafeMutablePointer(to: &hardware) {
            _ = VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                      allocator: nil, valueOut: $0)
        }
        usesHardware = hardware?.takeRetainedValue() as? Bool ?? false
        self.session = session
        self.format = format
        return true
    }
}

/// Passes on the first answer it is given, and no other.
private struct Once: Sendable {
    private let done: OSAllocatedUnfairLock<(@Sendable (DecodedPicture?) -> Void)?>

    init(_ done: @escaping @Sendable (DecodedPicture?) -> Void) {
        self.done = OSAllocatedUnfairLock(initialState: done)
    }

    func callAsFunction(_ picture: DecodedPicture?) {
        let done = self.done.withLock { done in
            defer { done = nil }
            return done
        }
        done?(picture)
    }
}
