import AVFAudio
import Foundation
import Testing
@testable import DaylightMedia

/// A Mac's sound from its packets to an output that is only memory. Nothing
/// is played.
@Suite(.timeLimit(.minutes(1))) struct MacSoundTests {
    private let output = SyntheticSoundOutput()
    private let clock = SyntheticClock()
    private let sound: MacSound
    private let packets: [Data]

    init() throws {
        sound = MacSound(output: output, retry: .seconds(600), now: clock.timing.now)
        packets = try #require(SyntheticSound.packets(200)).enumerated().map {
            SyntheticSound.packet($1, sequence: UInt16(truncatingIfNeeded: 0xFFF0 + $0))
        }
    }

    /// Plays the packets in `range` as they would come, without those in
    /// `lost`, and gives what was heard.
    private func hear(_ range: Range<Int>, without lost: Set<Int> = []) -> [Float] {
        range.flatMap { index in
            clock.advance(by: .milliseconds(5))
            if !lost.contains(index) { sound.receive(packets[index]) }
            sound.settle()
            return output.read(SoundFormat.packetFrames)
        }
    }

    private func expectTones(in samples: some Collection<Float>) {
        for (channel, frequency) in [SyntheticSound.left, SyntheticSound.right].enumerated() {
            let amount = SyntheticSound.amount(of: frequency, in: samples, channel: channel)
            #expect(abs(amount - SyntheticSound.amplitude) < 0.03)
        }
    }

    @Test func playsWhatAMacSends() {
        #expect(sound.start())
        let heard = hear(0..<200)
        #expect(heard.prefix(480).allSatisfy { $0 == 0 })
        // Half a second, once it has begun, which is a whole number of waves.
        expectTones(in: heard.suffix(48_000))
        #expect(sound.concealed == 0)
    }

    @Test func hidesALostPacketAndCountsIt() {
        #expect(sound.start())
        let heard = hear(0..<200, without: [100])
        #expect(sound.concealed == 1)
        #expect(!heard.suffix(60_000).contains { abs($0) > 0.75 })
        expectTones(in: heard.suffix(24_000))
    }

    @Test func isSilentUntilStartedAndOnceStopped() {
        #expect(hear(0..<40).allSatisfy { $0 == 0 } && output.starts == 0)
        #expect(sound.start())
        #expect(hear(40..<100).contains { $0 != 0 })
        sound.stop()
        #expect(!output.isPlaying && hear(100..<120).allSatisfy { $0 == 0 })
        // Then it goes on from the newest, and what came between is not
        // heard, nor counted as lost.
        #expect(sound.start())
        expectTones(in: hear(120..<200).suffix(24_000))
        #expect(output.starts == 2 && sound.concealed == 0)
    }

    @Test func goesOnWithAnotherOutput() {
        #expect(sound.start())
        _ = hear(0..<60)
        output.change()
        sound.settle()
        #expect(output.starts == 2)
        expectTones(in: hear(60..<140).suffix(24_000))
        // One that doesn't work leaves it silent until there is another.
        output.breakDown()
        output.change()
        sound.settle()
        #expect(!output.isPlaying && hear(140..<150).allSatisfy { $0 == 0 })
        output.breakDown(false)
        output.change()
        sound.settle()
        #expect(output.isPlaying)
        sound.stop()
        output.change()
        sound.settle()
        #expect(!output.isPlaying)
    }

    /// Nothing says when an output that failed would work again.
    @Test func triesAgainUntilTheOutputWorks() async throws {
        let sound = MacSound(output: output, retry: .milliseconds(5), now: clock.timing.now)
        #expect(sound.start())
        output.breakDown()
        output.change()
        sound.settle()
        #expect(!output.isPlaying)
        try await Task.sleep(for: .milliseconds(30))
        #expect(!output.isPlaying && output.starts == 1)
        output.breakDown(false)
        while !output.isPlaying { try await Task.sleep(for: .milliseconds(2)) }
        #expect(output.starts == 2)
        // Once stopped, it stays so.
        output.breakDown()
        output.change()
        sound.stop()
        output.breakDown(false)
        try await Task.sleep(for: .milliseconds(30))
        #expect(!output.isPlaying && output.starts == 2)
    }

    @Test func saysWhenItCantPlay() {
        output.breakDown()
        #expect(!sound.start())
        output.breakDown(false)
        output.change()
        sound.settle()
        #expect(output.starts == 0)
        #expect(sound.start())
        sound.end()
        sound.settle()
        #expect(!output.isPlaying && !sound.start())
    }

    @Test func passesOverWhatIsNotSound() {
        #expect(sound.start())
        _ = hear(0..<60)
        var random = SeededGenerator(3)
        for size in [0, 1, 12, 139, 140, 152, 1142] { sound.receive(Data(random.bytes(size))) }
        expectTones(in: hear(60..<140).suffix(24_000))
    }

    /// The system's engine reads the sound and gives it to its output with
    /// the two sides where they belong, whatever rate that runs at.
    @Test(arguments: [48_000.0, 44_100]) func playsThroughTheSystemsEngine(rate: Double) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let output = EngineSoundOutput { engine in
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        }
        let sound = MacSound(output: output, now: clock.timing.now)
        #expect(sound.start())
        let engine = try #require(output.engine)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
        var heard: [Float] = []
        for packet in packets {
            clock.advance(by: .milliseconds(5))
            sound.receive(packet)
            sound.settle()
            // 5 ms, and a whole number of frames at either rate over two.
            let frames = AVAudioFrameCount(rate / 200) + (heard.count / 2 % 441 == 220 ? 1 : 0)
            #expect(try engine.renderOffline(frames, to: buffer) == .success)
            let sides = try #require(buffer.floatChannelData)
            for frame in 0..<Int(buffer.frameLength) { heard += [sides[0][frame], sides[1][frame]] }
        }
        let steady = heard.suffix(Int(rate) / 2 * 2)
        for (channel, frequency) in [SyntheticSound.left, SyntheticSound.right].enumerated() {
            // The amount is worked out for 48,000 frames a second.
            let amount = SyntheticSound.amount(of: frequency * 48_000 / rate, in: steady, channel: channel)
            #expect(abs(amount - SyntheticSound.amplitude) < 0.03)
        }
        sound.stop()
        #expect(output.engine == nil)
    }
}
