import DaylightDirect
import Foundation
import os
import Testing
@testable import DaylightMedia

/// The receiver with a stand-in for the decoder, which takes the made-up
/// pictures of these tests for real ones, and a clock that the tests move.
@Suite(.timeLimit(.minutes(1))) struct MediaReceiverTests {
    private struct Receiving {
        let link = SyntheticTransport()
        let log = DecodingLog()
        let clock = SyntheticClock()
        let decoder: SyntheticDecoder
        let receiver: MediaReceiver

        init(refuses: Set<UInt32> = [], starts: Bool = true) {
            decoder = SyntheticDecoder(log, refuses: refuses)
            receiver = MediaReceiver(codec: .h264, over: link, decoder: decoder, timing: clock.timing) { [log] in
                log.add(.shown($0.number))
            }
            if starts { receiver.start() }
        }

        /// Moves the clock on, a second at a time, and returns what the
        /// Mac is asked each second.
        func seconds(_ count: Int) async -> [Data] {
            var asked: [Data] = []
            for _ in 0..<count {
                clock.advance(by: .seconds(1))
                asked += await link.nextMessages(1)
            }
            return asked
        }

        /// Whether the desktop goes on, once the receiver has read all it
        /// was given and looked at the clock.
        func goesOn() async -> Bool {
            await link.drained()
            await clock.looked()
            return !link.hasFailed
        }
    }

    /// The first picture of a stream is a keyframe, and each of the others
    /// needs the one before it.
    private static func picture(_ seed: UInt64, _ video: inout SyntheticVideo,
                                isKeyframe: Bool? = nil) -> (bytes: Data, datagrams: [Data?]) {
        let isKeyframe = isKeyframe ?? (video.number == 1)
        let bytes = SyntheticVideo.picture(3000, isKeyframe: isKeyframe, seed: seed)
        return (bytes, SyntheticTransport.datagrams(video.packets(of: bytes, isKeyframe: isKeyframe)))
    }

    private static let sound = SyntheticTransport.datagram(2, Data(count: 140))

    /// A request for a keyframe that carries `newest`.
    private static func request(_ newest: UInt32?) -> Data {
        MediaMessage.keyframeRequest(newest: newest).bytes
    }

    @Test func givesOutPicturesInOrder() async {
        let receiving = Receiving()
        var video = SyntheticVideo()
        let first = Self.picture(1, &video), second = Self.picture(2, &video)
        // However much sound comes first, it isn't taken for bad video.
        receiving.link.give((0..<300).map { _ in Self.sound } + first.datagrams)
        // Two of its packets are lost, and there is sound between the rest.
        receiving.link.give(second.datagrams.dropFirst(2).flatMap { [$0, SyntheticTransport.datagram(2, Data([1]))] })
        await receiving.log.wait(for: .shown(2))
        #expect(receiving.decoder.pictures.map(\.bytes) == [first.bytes, second.bytes])
        #expect(receiving.log.shown == [1, 2])
        #expect(!receiving.link.wasAskedAhead)
        receiving.receiver.stop()
        #expect(await receiving.link.failed() == 0)
        #expect(receiving.link.sent == [])
    }

    @Test func endsTheDesktopWhenNothingCanBeRead() async {
        let receiving = Receiving()
        var video = SyntheticVideo()
        // A version the kit doesn't know, and a packet that isn't one.
        let unreadable = [Data([2, 1]) + Data(count: 100), SyntheticTransport.datagram(1, Data(count: 100))]
        let almost = (0..<MediaReceiver.mostUnreadable - 1).map { unreadable[$0 % 2] }
        let first = Self.picture(1, &video), second = Self.picture(2, &video), missed = Self.picture(3, &video)
        // One that can be read starts the count again.
        receiving.link.give(almost + first.datagrams + almost + second.datagrams)
        await receiving.log.wait(for: .shown(2))
        receiving.link.give(almost + [unreadable[0]] + missed.datagrams)
        for await _ in receiving.link.failures { break }
        #expect(!receiving.link.isAsked)
        #expect(receiving.log.shown == [1, 2])
        #expect(receiving.link.sent == [])
    }

    @Test func endsTheDesktopWhenNoMoreCanCome() async {
        let receiving = Receiving()
        receiving.link.give([nil])
        for await _ in receiving.link.failures { break }
        #expect(!receiving.link.isAsked)
        // The decoder lets go of the hardware.
        await receiving.log.wait(for: .reset)
    }

    @Test func givesOutNothingOnceStopped() async throws {
        let receiving = Receiving()
        var video = SyntheticVideo()
        receiving.receiver.stop()
        receiving.link.give(Self.picture(1, &video).datagrams + [nil])
        // It had asked for one datagram already, and asks for no more. Nor
        // does it ask the Mac for anything, or give the desktop up, however
        // long it has shown nothing.
        receiving.clock.advance(by: .seconds(60))
        try await Task.sleep(for: .milliseconds(100))
        #expect(!receiving.link.isAsked)
        #expect(await receiving.link.failed() == 0)
        #expect(receiving.link.sent == [])
        #expect(receiving.log.all == [.reset])
    }

    @Test func doesNothingIfStartedOnceStopped() async throws {
        let receiving = Receiving(starts: false)
        receiving.receiver.stop()
        receiving.receiver.start()
        receiving.clock.advance(by: .seconds(60))
        try await Task.sleep(for: .milliseconds(100))
        #expect(!receiving.link.isAsked)
        #expect(await receiving.link.failed() == 0)
        #expect(receiving.link.sent == [])
    }

    /// The session lets go of its media when it ends, with a datagram still
    /// asked for.
    @Test func isLetGoOfWhileItWaits() async throws {
        let link = SyntheticTransport()
        weak var receiver: MediaReceiver?
        do {
            let made = MediaReceiver(codec: .h264, over: link, decoder: SyntheticDecoder(DecodingLog())) { _ in }
            made.start()
            receiver = made
        }
        #expect(link.isAsked)
        // A look at how its media is doing may hold it for a moment.
        for _ in 0..<200 where receiver != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(receiver == nil)
        link.give([nil])
    }

    // MARK: Keyframes

    @Test func asksForAKeyframeWhenAPictureIsLost() async {
        let receiving = Receiving()
        var video = SyntheticVideo()
        receiving.link.give(Self.picture(1, &video).datagrams)
        await receiving.log.wait(for: .shown(1))
        // The second never comes, and by the fifth it no longer can.
        _ = Self.picture(2, &video)
        receiving.link.give((3...5).flatMap { Self.picture($0, &video).datagrams })
        #expect(await receiving.link.nextMessages(1) == [Self.request(5)])
        receiving.link.give(Self.picture(6, &video, isKeyframe: true).datagrams)
        await receiving.log.wait(for: .shown(6))
        #expect(receiving.log.shown == [1, 6])
        // It asked once, however many packets said the same.
        #expect(receiving.link.sent.count == 1)
    }

    @Test func asksForAKeyframeWhenAPictureCannotBeDecoded() async {
        let receiving = Receiving(refuses: [2])
        var video = SyntheticVideo()
        receiving.link.give(Self.picture(1, &video).datagrams + Self.picture(2, &video).datagrams)
        // The second came whole, so the keyframe must be a later one.
        #expect(await receiving.link.nextMessages(1) == [Self.request(3)])
        receiving.link.give(Self.picture(3, &video).datagrams + Self.picture(4, &video, isKeyframe: true).datagrams)
        await receiving.log.wait(for: .shown(4))
        // The third needed the second, so the decoder never saw it.
        #expect(receiving.log.asked == [1, 2, 4])
        #expect(receiving.log.shown == [1, 4])
        #expect(receiving.log.resets == 1)
        #expect(receiving.link.sent.count == 1)
    }

    /// The first keyframe can be lost like any other picture, but may just
    /// as well be on its way still.
    @Test func asksForTheFirstKeyframeIfItDoesNotCome() async {
        let receiving = Receiving()
        var video = SyntheticVideo()
        // Too few of its packets to make it whole.
        receiving.link.give(Array(Self.picture(1, &video, isKeyframe: true).datagrams.prefix(2)))
        #expect(await receiving.goesOn())
        #expect(receiving.link.sent == [])
        receiving.clock.advance(by: .milliseconds(300))
        #expect(await receiving.link.nextMessages(1) == [Self.request(1)])
        receiving.link.give(Self.picture(2, &video, isKeyframe: true).datagrams)
        await receiving.log.wait(for: .shown(2))
        #expect(receiving.log.shown == [2])
    }

    /// The Mac's answer can be lost too.
    @Test func asksAgainUntilAKeyframeComes() async {
        let receiving = Receiving()
        var video = SyntheticVideo()
        receiving.link.give(Self.picture(1, &video).datagrams)
        await receiving.log.wait(for: .shown(1))
        _ = Self.picture(2, &video)
        receiving.link.give((3...5).flatMap { Self.picture($0, &video).datagrams })
        #expect(await receiving.link.nextMessages(1) == [Self.request(5)])
        // More of the fifth picture came after that, which is as useless.
        await receiving.link.drained()
        receiving.clock.advance(by: .milliseconds(250))
        #expect(await receiving.link.nextMessages(1) == [Self.request(5)])
        // Then nothing comes at all.
        #expect(await receiving.seconds(2) == [Self.request(5), Self.request(5)])
        receiving.link.give(Self.picture(6, &video, isKeyframe: true).datagrams)
        await receiving.log.wait(for: .shown(6))
        #expect(receiving.link.sent.count == 4)
    }

    // MARK: Giving up

    /// Sound and packets that make no picture are not progress.
    @Test func endsADesktopWhosePicturesStop() async throws {
        let receiving = Receiving()
        var video = SyntheticVideo()
        receiving.link.give(Self.picture(1, &video).datagrams)
        await receiving.log.wait(for: .shown(1))
        #expect(await receiving.goesOn())
        // It asks for a keyframe each second, with the last picture it saw.
        for _ in 0..<4 {
            receiving.link.give([Self.sound])
            #expect(await receiving.seconds(1) == [Self.request(1)])
        }
        receiving.clock.advance(by: .milliseconds(900))
        #expect(await receiving.goesOn())
        receiving.clock.advance(by: .milliseconds(100))
        for await _ in receiving.link.failures { break }
        // It takes the datagram it had asked for, and asks for no more.
        receiving.link.give([Self.sound])
        try await Task.sleep(for: .milliseconds(50))
        #expect(!receiving.link.isAsked)
        #expect(receiving.link.sent.count == 4)
        await receiving.log.wait(for: .reset)
        #expect(await receiving.link.failed() == 0)
    }

    @Test func endsADesktopThatNeverShowsAPicture() async {
        let receiving = Receiving()
        receiving.link.give([Self.sound])
        #expect(await receiving.goesOn())
        #expect(await receiving.seconds(9) == Array(repeating: Self.request(nil), count: 9))
        receiving.clock.advance(by: .milliseconds(900))
        #expect(await receiving.goesOn())
        receiving.clock.advance(by: .milliseconds(100))
        for await _ in receiving.link.failures { break }
        #expect(receiving.link.sent.count == 9)
    }

    /// A session makes its media before the Mac has agreed to send any.
    @Test func countsFromWhenItStarts() async {
        let receiving = Receiving(starts: false)
        receiving.clock.advance(by: .seconds(9))
        receiving.receiver.start()
        #expect(await receiving.goesOn())
        #expect(await receiving.seconds(9) == Array(repeating: Self.request(nil), count: 9))
        #expect(await receiving.goesOn())
        receiving.clock.advance(by: .seconds(1))
        for await _ in receiving.link.failures { break }
    }

    /// Each picture gives the desktop as long again.
    @Test func keepsADesktopWhosePicturesKeepComing() async {
        let receiving = Receiving()
        var video = SyntheticVideo()
        for seed in 1...4 as ClosedRange<UInt64> {
            receiving.link.give(Self.picture(seed, &video).datagrams)
            await receiving.log.wait(for: .shown(UInt32(seed)))
            #expect(await receiving.goesOn())
            receiving.clock.advance(by: .seconds(4))
        }
        // Sixteen seconds in, four after the last picture.
        #expect(await receiving.goesOn())
        receiving.clock.advance(by: .seconds(1))
        for await _ in receiving.link.failures { break }
        #expect(receiving.log.shown == [1, 2, 3, 4])
    }

    /// The receiver's own clock, and the time it takes to give up on the
    /// first picture cut short.
    @Test func looksAtTheTimeItself() async {
        var timing = MediaReceiver.Timing()
        timing.video.first = .milliseconds(300)
        let link = SyntheticTransport(), clock = ContinuousClock(), began = clock.now
        let receiver = MediaReceiver(codec: .h264, over: link, decoder: SyntheticDecoder(DecodingLog()),
                                     timing: timing) { _ in }
        receiver.start()
        for await _ in link.failures { break }
        let took = began.duration(to: clock.now)
        // Long before the ten seconds that a first picture really has.
        #expect(took >= .milliseconds(300) && took < .seconds(5))
        #expect(link.sent == [])
    }
}
