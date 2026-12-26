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

        init(holds: Bool = false, refuses: Set<UInt32> = [], starts: Bool = true) {
            decoder = SyntheticDecoder(log, holds: holds, refuses: refuses)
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

        /// Every report so far of how the media is arriving.
        var reports: [Report] { link.reports.map(Report.init) }
    }

    /// A report as a Mac reads it, taken apart by hand from the layout.
    private struct Report: Equatable {
        var newest: UInt32 = 0
        var datagrams: UInt32 = 0
        var bytes: UInt32 = 0
        var queue: UInt16 = 0
        var interval: UInt16 = 0
        var skippedPictures: UInt32 = 0
        var rebuiltPackets: UInt32 = 0
        var concealedSound: UInt32 = 0

        init() {}

        init(_ message: Data) {
            precondition(message.count == 30 && message.prefix(2) == Data([1, 2]), "Not a report")
            let bytes = [UInt8](message)
            func number(_ range: Range<Int>) -> UInt32 { bytes[range].reduce(0) { $0 << 8 | UInt32($1) } }
            newest = number(2..<6)
            datagrams = number(6..<10)
            self.bytes = number(10..<14)
            queue = UInt16(number(14..<16))
            interval = UInt16(number(16..<18))
            skippedPictures = number(18..<22)
            rebuiltPackets = number(22..<26)
            concealedSound = number(26..<30)
        }

        /// As it would be if no time had passed since the one before.
        var timeless: Report {
            var report = self
            report.interval = 0
            return report
        }
    }

    /// Gives each datagram the sequence number after the last, and says
    /// that the Mac let them go a millisecond apart.
    private static func numbered(_ datagrams: [Data?], from sequence: inout UInt32) -> [Data] {
        datagrams.compactMap(\.self).map { datagram in
            defer { sequence &+= 1 }
            return SyntheticTransport.datagram(datagram[1], datagram.dropFirst(10), sequence: sequence,
                                               sent: sequence &* 1000)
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

    @Test func optedInHostReceivesTheTimeUntilVideoResumes() async {
        let r = Receiving()
        defer { r.receiver.stop() }
        r.receiver.receive(Data([1, 8, 1]))
        var video = SyntheticVideo()
        r.link.give(Self.picture(1, &video).datagrams)
        await r.log.wait(for: .shown(1))
        _ = Self.picture(2, &video)
        r.link.give((3...5).flatMap { Self.picture($0, &video).datagrams })
        #expect(await r.link.nextMessages(1) == [Self.request(5)])
        // The first packet of picture five triggered the request. Drain
        // its remaining packets before advancing to the retry deadline.
        await r.link.drained()
        r.clock.advance(by: .milliseconds(250))
        #expect(await r.link.nextMessages(1) == [Self.request(5)])
        // A retry must not restart the clock for the recovery report.
        r.clock.advance(by: .milliseconds(50))
        r.link.give(Self.picture(6, &video, isKeyframe: true).datagrams)
        await r.log.wait(for: .shown(6))
        #expect(await r.link.nextMessages(1) == [Data([1, 9, 1, 44])])
    }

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

    /// On a still desktop the next few pictures may be hundreds of
    /// milliseconds away. A request needn't discard a late repair.
    @Test(arguments: [false, true])
    func asksForAMissingDependencyBeforeThePictureWindowFills(partial: Bool) async {
        let receiving = Receiving()
        defer { receiving.receiver.stop() }
        var video = SyntheticVideo(number: .max)
        receiving.link.give(Self.picture(1, &video, isKeyframe: true).datagrams)
        await receiving.log.wait(for: .shown(.max))
        let second = Self.picture(2, &video), third = Self.picture(3, &video, isKeyframe: false)
        // Either only part of the second picture arrives, or only the third.
        receiving.link.give(partial ? Array(second.datagrams.prefix(1)) : third.datagrams)
        #expect(await receiving.goesOn())
        receiving.clock.advance(by: .milliseconds(99))
        #expect(await receiving.goesOn())
        #expect(receiving.link.sent == [])
        receiving.clock.advance(by: .milliseconds(1))
        #expect(await receiving.goesOn())
        #expect(receiving.link.sent == [Self.request(partial ? 0 : 1)])
        // Late duplicates mustn't restart the wait or provoke more requests.
        receiving.link.give(partial ? Array(second.datagrams.prefix(1)) : third.datagrams)
        await receiving.link.drained()
        receiving.clock.advance(by: .milliseconds(300))
        #expect(await receiving.goesOn())
        #expect(receiving.link.sent.count == 1)
        receiving.link.give(second.datagrams + third.datagrams)
        await receiving.log.wait(for: .shown(1))
        #expect(receiving.log.shown == [.max, 0, 1])
        receiving.clock.advance(by: .milliseconds(200))
        #expect(await receiving.goesOn())
        #expect(receiving.link.sent.count == 1)
    }

    @Test func aReorderedPictureCancelsItsRecoveryDeadline() async {
        let receiving = Receiving()
        defer { receiving.receiver.stop() }
        var video = SyntheticVideo()
        receiving.link.give(Self.picture(1, &video).datagrams)
        await receiving.log.wait(for: .shown(1))
        let second = Self.picture(2, &video), third = Self.picture(3, &video)
        receiving.link.give(third.datagrams)
        #expect(await receiving.goesOn())
        receiving.clock.advance(by: .milliseconds(90))
        receiving.link.give(second.datagrams)
        await receiving.log.wait(for: .shown(3))
        receiving.clock.advance(by: .milliseconds(200))
        #expect(await receiving.goesOn())
        #expect(receiving.link.sent == [])
        #expect(receiving.log.shown == [1, 2, 3])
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

    /// The first or a replacement keyframe can take longer to arrive
    /// than the usual request interval. Reordering may delay its header.
    @Test(arguments: [false, true])
    func letsAnArrivingKeyframeFinish(replacing: Bool) async {
        let receiving = Receiving()
        defer { receiving.receiver.stop() }
        var video = SyntheticVideo()
        if replacing {
            receiving.link.give(Self.picture(1, &video).datagrams)
            await receiving.log.wait(for: .shown(1))
            _ = Self.picture(2, &video)
            receiving.link.give((3...5).flatMap { Self.picture($0, &video).datagrams })
            #expect(await receiving.goesOn())
            #expect(receiving.link.sent == [Self.request(5)])
        }
        let number = video.number
        let bytes = SyntheticVideo.picture(15_000, isKeyframe: true, seed: 2)
        let keyframe = SyntheticTransport.datagrams(video.packets(of: bytes, isKeyframe: true))
        // Exercise both a known keyframe and one whose header is
        // missing until parity repairs it.
        let packets = keyframe.dropFirst(replacing ? 1 : 0)
        for packet in packets.prefix(13) {
            receiving.link.give([packet])
            await receiving.link.drained()
            receiving.clock.advance(by: .milliseconds(50))
            #expect(await receiving.goesOn())
        }
        receiving.link.give(Array(packets.dropFirst(13)))
        await receiving.log.wait(for: .shown(number))
        #expect(await receiving.goesOn())
        #expect(receiving.link.sent == (replacing ? [Self.request(5)] : []))
    }

    @Test func repeatedShardsDoNotKeepALostKeyframeAlive() async {
        let receiving = Receiving()
        defer { receiving.receiver.stop() }
        var video = SyntheticVideo()
        let keyframe = Self.picture(1, &video).datagrams
        receiving.link.give([keyframe[0]])
        await receiving.link.drained()
        for _ in 0..<6 {
            receiving.clock.advance(by: .milliseconds(50))
            receiving.link.give([keyframe[0]])
            #expect(await receiving.goesOn())
        }
        #expect(receiving.link.sent == [Self.request(1)])
        // Even once a request has gone, a duplicate isn't new information.
        receiving.clock.advance(by: .milliseconds(250))
        receiving.link.give([keyframe[0]])
        #expect(await receiving.goesOn())
        #expect(receiving.link.sent == [Self.request(1)])
    }

    @Test func latePacketsFromAShownPictureDoNotPromptAnotherRequest() async {
        let receiving = Receiving()
        defer { receiving.receiver.stop() }
        var video = SyntheticVideo()
        let first = Self.picture(1, &video)
        receiving.link.give(first.datagrams)
        await receiving.log.wait(for: .shown(1))
        video.number = 5
        receiving.link.give([Self.picture(5, &video).datagrams[0]])
        #expect(await receiving.goesOn())
        #expect(receiving.link.sent == [Self.request(5)])
        receiving.clock.advance(by: .milliseconds(250))
        receiving.link.give(first.datagrams)
        #expect(await receiving.goesOn())
        #expect(receiving.link.sent == [Self.request(5)])
    }

    @Test func evenNewShardsDoNotDelayRecoveryBeyondTheStallLimit() async {
        let receiving = Receiving()
        defer { receiving.receiver.stop() }
        var video = SyntheticVideo()
        let bytes = SyntheticVideo.picture(32_000, isKeyframe: true, seed: 2)
        let keyframe = SyntheticTransport.datagrams(video.packets(of: bytes, isKeyframe: true))
        for packet in keyframe.prefix(20) {
            receiving.link.give([packet])
            await receiving.link.drained()
            receiving.clock.advance(by: .milliseconds(50))
            #expect(await receiving.goesOn())
        }
        #expect(receiving.link.sent == [Self.request(1)])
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

    // MARK: Reports

    @Test func tellsTheMacWhatHasCome() async {
        let receiving = Receiving()
        var video = SyntheticVideo()
        var sequence: UInt32 = 40
        let first = Self.numbered(Self.picture(1, &video).datagrams + [Self.sound, Self.sound], from: &sequence)
        // One comes twice, and one can't be read at all.
        receiving.link.give(first + [first[1], Data([2, 1]) + Data(count: 100)])
        #expect(await receiving.goesOn())
        var expected = Report()
        expected.newest = sequence - 1
        expected.datagrams = UInt32(first.count)
        expected.bytes = UInt32(first.reduce(0) { $0 + $1.count })
        #expect(receiving.reports.last?.timeless == expected)

        // The counts are of everything so far.
        let second = Self.numbered(Self.picture(2, &video).datagrams, from: &sequence)
        receiving.link.give(second)
        #expect(await receiving.goesOn())
        expected.newest = sequence - 1
        expected.datagrams += UInt32(second.count)
        expected.bytes += UInt32(second.reduce(0) { $0 + $1.count })
        #expect(receiving.reports.last?.timeless == expected)
        await receiving.log.wait(for: .shown(2))
    }

    /// The Mac lowers its bitrate for every second without a report, so
    /// they go whether or not anything has come.
    @Test func reportsEachTimeItLooksThoughNothingComes() async {
        let receiving = Receiving()
        await receiving.clock.looked()
        receiving.clock.advance(by: .milliseconds(100))
        await receiving.clock.looked()
        receiving.clock.advance(by: .milliseconds(250))
        await receiving.clock.looked()
        let reports = receiving.reports
        #expect(reports.count >= 3)
        #expect(reports.allSatisfy { $0.timeless == Report() })
        // Each says how long it has been since the one before.
        #expect(reports.map { Int($0.interval) }.reduce(0, +) == 350)
        #expect(reports.map(\.interval).filter { $0 > 0 } == [100, 250])
        #expect(receiving.link.sent == [])
    }

    @Test func reportsTheQueueOnThePath() async {
        let receiving = Receiving()
        await receiving.clock.looked()
        /// A datagram of sound that the Mac let go at `sent`, in
        /// microseconds.
        func sound(_ sequence: UInt32, sent: UInt32) -> Data {
            SyntheticTransport.datagram(2, Data(count: 140), sequence: sequence, sent: sent)
        }
        // The first comes however long after it was let go.
        receiving.link.give([sound(1, sent: 5_000_000)])
        #expect(await receiving.goesOn())
        #expect(receiving.reports.last?.queue == 0)
        // The next was let go 100 ms later and comes 140 ms later.
        receiving.clock.advance(by: .milliseconds(140))
        receiving.link.give([sound(2, sent: 5_100_000)])
        #expect(await receiving.goesOn())
        #expect(receiving.reports.map(\.queue).max() == 40)
        // And nothing waits once the path has cleared.
        receiving.clock.advance(by: .milliseconds(60))
        receiving.link.give([sound(3, sent: 5_200_000)])
        #expect(await receiving.goesOn())
        #expect(receiving.reports.last?.queue == 0)
        #expect(receiving.reports.last?.datagrams == 3)
    }

    @Test func reportsWhatWasLostAndWhatWasRebuilt() async {
        let receiving = Receiving()
        var video = SyntheticVideo()
        let first = Self.picture(1, &video)
        _ = Self.picture(2, &video)
        let third = Self.picture(3, &video, isKeyframe: true)
        // The first comes without one of its packets, the second not at
        // all.
        receiving.link.give(Array(first.datagrams.dropFirst()))
        await receiving.log.wait(for: .shown(1))
        receiving.link.give(third.datagrams)
        await receiving.log.wait(for: .shown(3))
        #expect(await receiving.goesOn())
        #expect(receiving.reports.last?.skippedPictures == 1)
        #expect(receiving.reports.last?.rebuiltPackets == 1)
        #expect(receiving.reports.last?.concealedSound == 0)
        #expect(receiving.decoder.pictures.map(\.bytes) == [first.bytes, third.bytes])
    }

    @Test func goesOnReportingWhileTheDecoderIsSlow() async {
        let receiving = Receiving(holds: true)
        var video = SyntheticVideo()
        var sequence: UInt32 = 0
        receiving.link.give(Self.numbered(Self.picture(1, &video).datagrams, from: &sequence))
        await receiving.log.wait(for: .asked(1))
        #expect(await receiving.goesOn())
        let before = receiving.reports.count
        // The decoder still has the picture, and more come.
        let second = Self.numbered(Self.picture(2, &video).datagrams, from: &sequence)
        receiving.link.give(second)
        #expect(await receiving.goesOn())
        #expect(receiving.reports.count > before)
        #expect(receiving.reports.last?.newest == sequence - 1)
        #expect(receiving.log.shown == [])
        receiving.receiver.stop()
    }

    @Test func stopsReportingWhenTheDesktopStops() async throws {
        let receiving = Receiving()
        await receiving.clock.looked()
        receiving.receiver.stop()
        // A look that was under way may still report.
        try await Task.sleep(for: .milliseconds(30))
        let count = receiving.reports.count
        #expect(count > 0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(receiving.reports.count == count)
    }

    @Test func stopsReportingWhenItGivesTheDesktopUp() async throws {
        let receiving = Receiving()
        await receiving.clock.looked()
        receiving.clock.advance(by: .seconds(10))
        for await _ in receiving.link.failures { break }
        let count = receiving.reports.count
        try await Task.sleep(for: .milliseconds(100))
        #expect(receiving.reports.count == count)
        // The look that gave it up said nothing.
        #expect(receiving.reports.allSatisfy { $0.interval == 0 })
    }

    /// The receiver's own clock and waits, and the time it takes to give up
    /// on the first picture cut short.
    ///
    /// A busy machine runs looks late, or two as one, so what depends on
    /// that need only be seen once. A receiver that looks too seldom or too
    /// often never shows it, and the test runs out of time.
    @Test func looksAtTheTimeItself() async {
        while await !looksOnTime(), !Task.isCancelled {}
    }

    /// Whether a receiver's looks were a tenth of a second apart. Checks
    /// what is true of them however late they are.
    private func looksOnTime() async -> Bool {
        var timing = MediaReceiver.Timing()
        timing.video.first = .milliseconds(300)
        let link = SyntheticTransport(), clock = ContinuousClock(), began = clock.now
        let receiver = MediaReceiver(codec: .h264, over: link, decoder: SyntheticDecoder(DecodingLog()),
                                     timing: timing) { _ in }
        receiver.start()
        for await _ in link.failures { break }
        guard !Task.isCancelled else { return false }
        let took = began.duration(to: clock.now)
        #expect(took >= .milliseconds(300))
        #expect(link.sent == [])
        // Each look reports how long it had been, but for the one that gave
        // up. That was the first after 300 ms, and not after the ten
        // seconds that a first picture really has.
        let intervals = link.reports.map { Int($0[16]) << 8 | Int($0[17]) }
        #expect(intervals.reduce(0, +) <= 300)
        #expect(.milliseconds(intervals.reduce(0, +)) <= took)
        return (1...3).contains(intervals.count) && intervals.allSatisfy { $0 >= 90 }
    }
}
