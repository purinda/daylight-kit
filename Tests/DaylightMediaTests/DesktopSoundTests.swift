import DaylightDirect
import Foundation
import Testing
@testable import DaylightMedia

/// The sound of a desktop as it comes among its pictures, played to an
/// output that is only memory. Whatever becomes of it, the pictures go on.
@Suite(.timeLimit(.minutes(1))) struct DesktopSoundTests {
    /// A receiver that is given pictures and sound.
    private struct Receiving {
        let link = SyntheticTransport()
        let log = DecodingLog()
        let clock = SyntheticClock()
        let output: SyntheticSoundOutput
        let sound: MacSound
        let receiver: MediaReceiver
        var video = SyntheticVideo()

        init(output: SyntheticSoundOutput = SyntheticSoundOutput()) {
            self.output = output
            sound = MacSound(output: output, now: clock.now)
            receiver = MediaReceiver(codec: .h264, over: link, decoder: SyntheticDecoder(log), sound: sound,
                                     timing: clock.timing) { [log] in log.add(.shown($0.number)) }
            receiver.start()
        }

        /// The Mac sends the next picture, and it is shown.
        mutating func showPicture() async {
            let number = video.number
            link.give(DesktopSoundTests.picture(&video))
            await log.wait(for: .shown(number))
        }

        /// The sound hidden so far, as the Mac is told of it.
        func reported() async -> UInt32? {
            await link.drained()
            sound.settle()
            await clock.looked()
            return link.reports.last?.suffix(4).reduce(0) { $0 << 8 | UInt32($1) }
        }
    }

    private static func picture(_ video: inout SyntheticVideo) -> [Data?] {
        let isKeyframe = video.number == 1
        let bytes = SyntheticVideo.picture(3000, isKeyframe: isKeyframe, seed: UInt64(video.number))
        return SyntheticTransport.datagrams(video.packets(of: bytes, isKeyframe: isKeyframe))
    }

    /// The tones as the datagrams of a Mac.
    private static func sounds(_ count: Int) throws -> [Data] {
        try #require(SyntheticSound.packets(count)).enumerated().map {
            SyntheticTransport.datagram(2, SyntheticSound.packet($1, sequence: UInt16($0)))
        }
    }

    @Test func playsADesktopsSoundAmongItsPictures() async throws {
        let session = SyntheticSession(hasSound: true), output = SyntheticSoundOutput(), clock = SyntheticClock()
        let log = DecodingLog()
        async let playing = DesktopMedia.play(session, decoder: SyntheticDecoder(log), output: output,
                                              timing: clock.timing) { _ in }
        for await _ in session.playing { break }
        var video = SyntheticVideo()
        session.link.give(Self.picture(&video))
        let desktop = try await playing
        let sound = try #require(desktop.sound)
        // Silent until the app says otherwise.
        #expect(output.starts == 0)
        #expect(sound.start())

        var heard: [Float] = []
        for (index, datagram) in try Self.sounds(200).enumerated() {
            clock.advance(by: .milliseconds(5))
            // 50 pictures a second.
            session.link.give((index % 4 == 0 ? Self.picture(&video) : []) + [datagram])
            await session.link.drained()
            sound.settle()
            heard += output.read(SoundFormat.packetFrames)
        }
        for (channel, frequency) in [SyntheticSound.left, SyntheticSound.right].enumerated() {
            let amount = SyntheticSound.amount(of: frequency, in: heard.suffix(48_000), channel: channel)
            #expect(abs(amount - SyntheticSound.amplitude) < 0.03)
        }
        #expect(sound.concealed == 0)
        await log.wait(for: .asked(51))

        // It ends with the desktop, whatever the app still holds.
        session.end(.disconnected)
        sound.settle()
        #expect(!output.isPlaying && !sound.start())
    }

    @Test func hasNoSoundIfTheMacSendsNone() async throws {
        let session = SyntheticSession(), output = SyntheticSoundOutput(), clock = SyntheticClock()
        async let playing = DesktopMedia.play(session, decoder: SyntheticDecoder(DecodingLog()), output: output,
                                              timing: clock.timing) { _ in }
        for await _ in session.playing { break }
        var video = SyntheticVideo()
        session.link.give(Self.picture(&video))
        #expect(try await playing.sound == nil && output.starts == 0)
    }

    @Test func tellsTheMacWhatItHid() async throws {
        let receiving = Receiving()
        #expect(receiving.sound.start())
        for (index, datagram) in try Self.sounds(120).enumerated() where ![60, 61, 90].contains(index) {
            receiving.clock.advance(by: .milliseconds(5))
            receiving.link.give([datagram])
            await receiving.link.drained()
            receiving.sound.settle()
            _ = receiving.output.read(SoundFormat.packetFrames)
            if index == 40 { #expect(await receiving.reported() == 0) }
        }
        #expect(await receiving.reported() == 3)
    }

    /// Starting the system's output can take a while, and might never end.
    /// Neither the pictures nor what the Mac is told waits for it.
    @Test func picturesDontWaitForAnOutputThatIsStuck() async throws {
        let output = SyntheticSoundOutput(isStuck: true)
        var receiving = Receiving(output: output)
        let sound = receiving.sound
        let starting = Task.detached { sound.start() }
        await output.isReached()
        let datagrams = try Self.sounds(200)
        for _ in 0..<5 {
            receiving.link.give(datagrams)
            await receiving.showPicture()
        }
        await receiving.clock.looked()
        #expect(sound.waits == MacSound.mostWaiting)
        // Nor does the end of the desktop.
        receiving.receiver.stop()
        output.release()
        _ = await starting.value
        sound.settle()
        #expect(sound.waits == 0 && !output.isPlaying && !receiving.link.hasFailed)
    }

    /// Far more than the unreadable pictures that end a desktop.
    @Test func goesOnWithoutSoundThatCantBeRead() async {
        var receiving = Receiving()
        #expect(receiving.sound.start())
        var random = SeededGenerator(5)
        for _ in 0..<3 {
            receiving.link.give((0..<MediaReceiver.mostUnreadable).map { _ in
                SyntheticTransport.datagram(2, Data(random.bytes(140)))
            })
            await receiving.showPicture()
        }
        #expect(await receiving.reported() == 0)
        #expect(!receiving.link.hasFailed && receiving.output.read(480).allSatisfy { $0 == 0 })
    }

    @Test func goesOnWithoutAnOutput() async throws {
        let output = SyntheticSoundOutput()
        output.breakDown()
        var receiving = Receiving(output: output)
        #expect(!receiving.sound.start())
        receiving.link.give(try Self.sounds(40))
        await receiving.showPicture()
        #expect(await receiving.reported() == 0)
        #expect(!receiving.link.hasFailed)
    }
}
