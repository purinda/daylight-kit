import AudioToolbox
import Foundation
@testable import DaylightMedia

/// Sound made up for tests: a steady tone on the left and another on the
/// right. Nothing is recorded or played.
enum SyntheticSound {
    static let left = 440.0
    static let right = 1000.0
    static let amplitude = 0.5

    /// `frames` of the tones from frame `start`, left and right in turn.
    static func tones(from start: Int, frames: Int) -> [Float] {
        (start..<start + frames).flatMap { frame in
            [left, right].map { Float(amplitude * sin(2 * .pi * $0 * Double(frame) / Double(SoundFormat.rate))) }
        }
    }

    /// The tones as 5 ms Opus packets from the system's encoder, or nil if
    /// it has none.
    static func packets(_ count: Int) -> [Data]? {
        guard let encoder = SyntheticSoundEncoder() else { return nil }
        let packets = (0..<count).compactMap {
            encoder.encode(tones(from: $0 * SoundFormat.packetFrames, frames: SoundFormat.packetFrames))
        }
        return packets.count == count ? packets : nil
    }

    /// How much of `frequency` there is in one channel of `samples`, as the
    /// amplitude of its tone. Best over a whole number of its waves.
    static func amount(of frequency: Double, in samples: some Collection<Float>, channel: Int) -> Double {
        var (real, imaginary, frames) = (0.0, 0.0, 0)
        for (index, sample) in samples.enumerated() where index % 2 == channel {
            let angle = 2 * .pi * frequency * Double(index / 2) / Double(SoundFormat.rate)
            real += Double(sample) * cos(angle)
            imaginary += Double(sample) * sin(angle)
            frames += 1
        }
        return frames == 0 ? 0 : 2 * (real * real + imaginary * imaginary).squareRoot() / Double(frames)
    }
}

private final class SyntheticSoundEncoder {
    private let converter: AudioConverterRef
    private let samples = UnsafeMutableBufferPointer<Float>.allocate(
        capacity: SoundFormat.packetFrames * SoundFormat.channels)
    private var isHeld = false

    init?() {
        let frameSize = UInt32(SoundFormat.channels * MemoryLayout<Float>.size)
        var plain = AudioStreamBasicDescription(
            mSampleRate: Double(SoundFormat.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: frameSize,
            mFramesPerPacket: 1, mBytesPerFrame: frameSize, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var opus = AudioStreamBasicDescription(
            mSampleRate: Double(SoundFormat.rate), mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(SoundFormat.packetFrames), mBytesPerFrame: 0, mChannelsPerFrame: 2,
            mBitsPerChannel: 0, mReserved: 0)
        var converter: AudioConverterRef?
        guard AudioConverterNew(&plain, &opus, &converter) == noErr, let converter else { return nil }
        self.converter = converter
    }

    deinit {
        AudioConverterDispose(converter)
        samples.deallocate()
    }

    func encode(_ samples: [Float]) -> Data? {
        _ = self.samples.update(fromContentsOf: samples)
        isHeld = true
        var packet = [UInt8](repeating: 0, count: SoundDecoder.longestPacket)
        var (count, description) = (UInt32(1), AudioStreamPacketDescription())
        let status = packet.withUnsafeMutableBytes { bytes in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
            return AudioConverterFillComplexBuffer(converter, { _, count, list, _, context in
                let encoder = Unmanaged<SyntheticSoundEncoder>.fromOpaque(context!).takeUnretainedValue()
                return encoder.give(count, list)
            }, Unmanaged.passUnretained(self).toOpaque(), &count, &list, &description)
        }
        guard status == noErr || status == 1, count == 1 else { return nil }
        return Data(packet[Int(description.mStartOffset)..<Int(description.mStartOffset) + Int(description.mDataByteSize)])
    }

    private func give(_ count: UnsafeMutablePointer<UInt32>, _ list: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        guard isHeld else {
            count.pointee = 0
            return 1
        }
        isHeld = false
        count.pointee = UInt32(samples.count / 2)
        list.pointee.mBuffers.mData = UnsafeMutableRawPointer(samples.baseAddress)
        list.pointee.mBuffers.mDataByteSize = UInt32(samples.count * MemoryLayout<Float>.size)
        return noErr
    }
}

extension SyntheticSound {
    /// `opus` as the packet of sound that a Mac sends it in.
    static func packet(_ opus: Data, sequence: UInt16) -> Data {
        let padding = SoundPacket.payloadSize - opus.count
        return Data([0x80, 0x61, UInt8(sequence >> 8), UInt8(sequence & 0xFF)]) + Data(count: 8) + opus
            + Data(repeating: UInt8(padding), count: padding)
    }
}

/// An output that a test reads instead of a loudspeaker.
final class SyntheticSoundOutput: SoundOutput, @unchecked Sendable {
    private struct State {
        var ring: SoundRing?
        var changed: (@Sendable () -> Void)?
        var starts = 0
        var works = true
    }

    private let state = NSLock()
    private var held = State()
    /// Nil unless it is stuck: it is reached once, and then released.
    private let stuck: (reached: AsyncStream<Void>, reaching: AsyncStream<Void>.Continuation, gate: DispatchSemaphore)?

    /// An output that is stuck keeps whoever starts it until it is released.
    init(isStuck: Bool = false) {
        let (reached, reaching) = AsyncStream<Void>.makeStream()
        stuck = isStuck ? (reached, reaching, DispatchSemaphore(value: 0)) : nil
    }

    /// Returns once something waits for it to start.
    func isReached() async {
        guard let stuck else { return }
        for await _ in stuck.reached { return }
    }

    func release() { stuck?.gate.signal() }

    func start(_ ring: SoundRing, changed: @escaping @Sendable () -> Void) -> Bool {
        if let stuck {
            stuck.reaching.yield()
            stuck.gate.wait()
        }
        return state.withLock {
            guard held.works else { return false }
            held.ring = ring
            held.changed = changed
            held.starts += 1
            return true
        }
    }

    func stop() {
        state.withLock { held.ring = nil }
    }

    var starts: Int { state.withLock { held.starts } }
    var isPlaying: Bool { state.withLock { held.ring != nil } }

    func breakDown(_ isBroken: Bool = true) {
        state.withLock { held.works = !isBroken }
    }

    /// The output is another from now on.
    func change() {
        state.withLock { held.changed }?()
    }

    /// What it would have played: `frames` of them.
    func read(_ frames: Int) -> [Float] {
        var samples = [Float](repeating: 0, count: frames * 2)
        guard let ring = state.withLock({ held.ring }) else { return samples }
        samples.withUnsafeMutableBufferPointer { ring.read(into: $0) }
        return samples
    }
}
