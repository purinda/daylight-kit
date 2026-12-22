import CoreMedia
import CoreVideo
import DaylightDirect
import Foundation
import os
import VideoToolbox
@testable import DaylightMedia

/// Makes pictures and compresses them with the system's encoder, so that
/// tests can give a decoder real ones. It shares no code with what it
/// tests.
///
/// Each picture is one shade of grey, so a test can tell which picture a
/// decoder gave back. A `busy` one has noise over a third of it, which makes
/// it as large as a Mac's desktop can be.
///
/// It works on a thread of its own, and a test gives its thread up while it
/// waits. The simulator's HEVC encoder needs one of the threads that tests
/// run on, and stops for good when tests that wait for it hold them all.
final class SyntheticEncoder: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible {
        let step: String
        let status: OSStatus
        var description: String { "\(step) failed with \(status)" }
    }

    let codec: VideoCodec
    let width: Int
    let height: Int
    /// The encoder's thread. Only it touches the session and what changes.
    private let queue: DispatchQueue
    private let session: VTCompressionSession
    private var count = 0
    private var noise = SeededGenerator(7)

    /// A session on its way to or from the encoder's thread.
    private struct Session: @unchecked Sendable {
        let value: VTCompressionSession
    }

    init(_ codec: VideoCodec, width: Int = 640, height: Int = 360, kbps: Int = 4_000) async throws {
        self.codec = codec
        self.width = width
        self.height = height
        let queue = DispatchQueue(label: "app.daylight.kit.tests.encoder")
        self.queue = queue
        let made: Session = try await withCheckedThrowingContinuation { done in
            queue.async {
                done.resume(with: Result { Session(value: try Self.session(codec, width, height, kbps: kbps)) })
            }
        }
        session = made.value
    }

    private static func session(_ codec: VideoCodec, _ width: Int, _ height: Int,
                                kbps: Int) throws -> VTCompressionSession {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height),
            codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &session)
        guard status == noErr, let session else { throw Failure(step: "Making an encoder", status: status) }
        // As a Mac sends them: at once, each needing only those before it.
        for (key, value) in [(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue as CFTypeRef),
                             (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
                             (kVTCompressionPropertyKey_AverageBitRate, kbps * 1000 as CFNumber),
                             (kVTCompressionPropertyKey_ExpectedFrameRate, 60 as CFNumber),
                             (kVTCompressionPropertyKey_MaxKeyFrameInterval, 100_000 as CFNumber)] {
            let status = VTSessionSetProperty(session, key: key, value: value)
            guard status == noErr else { throw Failure(step: "Setting \(key)", status: status) }
        }
        return session
    }

    deinit {
        let session = Session(value: session)
        queue.async { VTCompressionSessionInvalidate(session.value) }
    }

    /// The shade of grey that tests give picture `index`. No two that follow
    /// each other are alike.
    static func shade(_ index: Int) -> UInt8 {
        UInt8(40 + index * 37 % 160)
    }

    /// The next picture, compressed, as a stream of NAL units each after a
    /// start code. A keyframe begins with its parameter sets.
    func picture(shade: UInt8, isKeyframe: Bool, busy: Bool = false) async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            queue.async {
                done.resume(with: Result { try self.compress(shade: shade, isKeyframe: isKeyframe, busy: busy) })
            }
        }
    }

    private func compress(shade: UInt8, isKeyframe: Bool, busy: Bool) throws -> Data {
        let pixels = try pixels(shade: shade, busy: busy)
        let time = CMTime(value: Int64(count), timescale: 60)
        count += 1
        let options = isKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let result = OSAllocatedUnfairLock<Result<Data, Failure>?>(initialState: nil)
        let codec = codec
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: time,
                                                     duration: .invalid, frameProperties: options,
                                                     infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample else {
                return result.withLock { $0 = .failure(Failure(step: "Compressing a picture", status: status)) }
            }
            let stream = Self.stream(sample, codec, wantsKeyframe: isKeyframe)
            result.withLock { $0 = stream }
        }
        guard status == noErr else { throw Failure(step: "Giving the encoder a picture", status: status) }
        // The answer has come by the time this returns.
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard let result = result.withLock(\.self) else { throw Failure(step: "Waiting for the encoder", status: -1) }
        return try result.get()
    }

    /// The grey in the middle of a decoded picture. A decoder gives pixels
    /// in whatever form suits the hardware, some of which can't be read, so
    /// they are copied into the form that pictures are made in here.
    static func shade(of decoded: CVPixelBuffer) throws -> Int {
        let (width, height) = (CVPixelBufferGetWidth(decoded), CVPixelBufferGetHeight(decoded))
        let pixels = try pixels(width, height)
        var session: VTPixelTransferSession?
        var status = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        guard status == noErr, let session else { throw Failure(step: "Making a copier", status: status) }
        defer { VTPixelTransferSessionInvalidate(session) }
        status = VTPixelTransferSessionTransferImage(session, from: decoded, to: pixels)
        guard status == noErr else { throw Failure(step: "Copying decoded pixels", status: status) }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let row = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)! + height / 2 * CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        return Int(row.load(fromByteOffset: width / 2, as: UInt8.self))
    }

    private static func pixels(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         attributes, &made)
        guard status == kCVReturnSuccess, let made else { throw Failure(step: "Making pixels", status: status) }
        return made
    }

    private func pixels(shade: UInt8, busy: Bool) throws -> CVPixelBuffer {
        let pixels = try Self.pixels(width, height)
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let luma = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)!
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        memset(luma, Int32(shade), rowBytes * height)
        if busy {
            // Rows of noise, away from the middle that tests read.
            for y in 0..<height / 3 {
                let row = UnsafeMutableRawBufferPointer(start: luma + y * rowBytes, count: width)
                for x in stride(from: 0, to: width - 7, by: 8) {
                    row.storeBytes(of: noise.next(), toByteOffset: x, as: UInt64.self)
                }
            }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(pixels, 1)!, 128,
               CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) * (height / 2))
        return pixels
    }

    private static func stream(_ sample: CMSampleBuffer, _ codec: VideoCodec,
                               wantsKeyframe: Bool) -> Result<Data, Failure> {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        guard isKeyframe == wantsKeyframe, let format = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample), let units = try? block.dataBytes()
        else { return .failure(Failure(step: "Reading a compressed picture", status: -2)) }
        let start = Data([0, 0, 0, 1])
        var stream = Data()
        if isKeyframe {
            guard let sets = sets(of: format, codec) else {
                return .failure(Failure(step: "Reading a keyframe's parameter sets", status: -3))
            }
            for set in sets { stream += start + set }
        }
        // The encoder puts each unit after its length.
        var offset = units.startIndex
        while offset + 4 <= units.endIndex {
            let length = units[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, offset + 4 + length <= units.endIndex else {
                return .failure(Failure(step: "Reading a compressed picture's units", status: -4))
            }
            stream += start + units[offset + 4..<offset + 4 + length]
            offset += 4 + length
        }
        return .success(stream)
    }

    private static func sets(of format: CMFormatDescription, _ codec: VideoCodec) -> [Data]? {
        func set(_ index: Int, _ count: inout Int) -> Data? {
            var bytes: UnsafePointer<UInt8>?
            var size = 0
            let status = codec == .h264
                ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            guard status == noErr, let bytes else { return nil }
            return Data(bytes: bytes, count: size)
        }
        var count = 0
        guard let first = set(0, &count) else { return nil }
        var sets = [first]
        for index in 1..<count {
            guard let next = set(index, &count) else { return nil }
            sets.append(next)
        }
        return sets
    }
}
