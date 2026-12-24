import AudioToolbox
import Foundation

/// How a Mac's sound is laid out: 48,000 frames a second, each a sample for
/// the left and one for the right.
enum SoundFormat {
    static let rate = 48_000
    static let channels = 2
    /// The frames in one packet, which is 5 ms.
    static let packetFrames = 240
}

/// Turns Opus packets into sound with the system's decoder. One queue uses
/// it.
final class SoundDecoder {
    /// The longest packet that Opus allows for one frame of sound.
    static let longestPacket = 1275
    /// What the system's decoder is told when it asks for a second packet.
    private static let noMorePackets: OSStatus = 1

    private let converter: AudioConverterRef
    private let input = Input()
    private var samples = [Float](repeating: 0, count: SoundFormat.packetFrames * SoundFormat.channels)

    /// Nil if this device can't decode such sound.
    init?() {
        var opus = AudioStreamBasicDescription(
            mSampleRate: Double(SoundFormat.rate), mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(SoundFormat.packetFrames), mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(SoundFormat.channels), mBitsPerChannel: 0, mReserved: 0)
        let frameSize = UInt32(SoundFormat.channels * MemoryLayout<Float>.size)
        var plain = AudioStreamBasicDescription(
            mSampleRate: Double(SoundFormat.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: frameSize,
            mFramesPerPacket: 1, mBytesPerFrame: frameSize, mChannelsPerFrame: UInt32(SoundFormat.channels),
            mBitsPerChannel: UInt32(8 * MemoryLayout<Float>.size), mReserved: 0)
        var converter: AudioConverterRef?
        guard AudioConverterNew(&opus, &plain, &converter) == noErr, let converter else { return nil }
        self.converter = converter
    }

    deinit { AudioConverterDispose(converter) }

    /// Decodes the packet that follows the last one, or, given nil, makes up
    /// sound for one that was lost from what came before it. Gives `use` the
    /// samples, left and right in turn, which are only good until it
    /// returns: a packet's worth, or fewer from the first packet of all.
    ///
    /// Returns false, having given `use` nothing, if the packet can't be
    /// decoded. The next one still can.
    func decode(_ packet: Data?, use: (UnsafeBufferPointer<Float>) -> Void) -> Bool {
        if let packet {
            guard (1...Self.longestPacket).contains(packet.count) else { return false }
        }
        input.hold(packet)
        var frames = UInt32(SoundFormat.packetFrames)
        let status = samples.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: UInt32(SoundFormat.channels), mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            return AudioConverterFillComplexBuffer(converter, { _, count, list, descriptions, context in
                Unmanaged<Input>.fromOpaque(context!).takeUnretainedValue().give(count, list, descriptions)
            }, Unmanaged.passUnretained(input).toOpaque(), &frames, &list, nil)
        }
        // It stops for want of a second packet once it has used the first.
        guard status == noErr || status == Self.noMorePackets else {
            AudioConverterReset(converter)
            return false
        }
        // It passes over a packet of another length of sound in silence.
        guard frames > 0 else { return false }
        samples.withUnsafeBufferPointer { use(UnsafeBufferPointer(rebasing: $0[..<(Int(frames) * SoundFormat.channels)])) }
        return true
    }

    /// Forgets the sound so far, so that what comes next begins afresh.
    func reset() {
        AudioConverterReset(converter)
    }

    /// The one packet that the system's decoder may take next.
    private final class Input {
        private let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: SoundDecoder.longestPacket, alignment: 16)
        private let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
        private var isHeld = false

        init() { description.initialize(to: AudioStreamPacketDescription()) }

        deinit {
            bytes.deallocate()
            description.deallocate()
        }

        /// A lost packet is one with nothing in it.
        func hold(_ packet: Data?) {
            packet?.copyBytes(to: bytes)
            description.pointee.mDataByteSize = UInt32(packet?.count ?? 0)
            isHeld = true
        }

        func give(_ count: UnsafeMutablePointer<UInt32>, _ list: UnsafeMutablePointer<AudioBufferList>,
                  _ descriptions: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?) -> OSStatus {
            guard isHeld else {
                count.pointee = 0
                return SoundDecoder.noMorePackets
            }
            isHeld = false
            count.pointee = 1
            list.pointee.mBuffers.mData = bytes.baseAddress
            list.pointee.mBuffers.mDataByteSize = description.pointee.mDataByteSize
            descriptions?.pointee = description
            return noErr
        }
    }
}
