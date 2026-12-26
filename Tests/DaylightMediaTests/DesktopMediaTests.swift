import DaylightDirect
import Foundation
import os
import Testing
@testable import DaylightMedia

/// Playing a desktop, with stand-ins for the session, the decoder and the
/// clock.
@Suite(.timeLimit(.minutes(1))) struct DesktopMediaTests {
    /// What a caller of `play` hears, in the order it hears it.
    private final class Heard: Sendable {
        private let reasons = OSAllocatedUnfairLock(initialState: [EndReason]())
        let endings: AsyncStream<EndReason>
        private let ending: AsyncStream<EndReason>.Continuation

        init() { (endings, ending) = AsyncStream.makeStream() }

        func ended(_ reason: EndReason) {
            reasons.withLock { $0.append(reason) }
            ending.yield(reason)
        }

        var all: [EndReason] { reasons.withLock(\.self) }
    }

    /// The numbers of the pictures something was shown.
    private final class Shown: Sendable {
        private let numbers = OSAllocatedUnfairLock(initialState: [UInt32]())
        let pictures: AsyncStream<UInt32>
        private let showing: AsyncStream<UInt32>.Continuation

        init() { (pictures, showing) = AsyncStream.makeStream() }

        func show(_ picture: DecodedPicture) {
            numbers.withLock { $0.append(picture.number) }
            showing.yield(picture.number)
        }

        var all: [UInt32] { numbers.withLock(\.self) }

        func wait(for number: UInt32) async {
            for await next in pictures where next == number { return }
        }
    }

    private struct Playing {
        let session = SyntheticSession()
        let log = DecodingLog()
        let clock = SyntheticClock()
        let heard = Heard()
        let decoder: SyntheticDecoder
        var video = SyntheticVideo()

        init(holds: Bool = false) {
            decoder = SyntheticDecoder(log, holds: holds)
        }

        /// Plays the desktop in a task of its own.
        func play(localCursor: Bool = false) -> Play {
            Task { [session, decoder, clock, heard] in
                do throws(LaunchError) {
                    return .success(try await DesktopMedia.play(session, decoder: decoder, output: SyntheticSoundOutput(),
                                                            timing: clock.timing, localCursor: localCursor) {
                        heard.ended($0)
                    })
                } catch {
                    return .failure(error)
                }
            }
        }

        /// The Mac sends the next picture.
        mutating func sendPicture() {
            let isKeyframe = video.number == 1
            let bytes = SyntheticVideo.picture(3000, isKeyframe: isKeyframe, seed: UInt64(video.number))
            session.link.give(SyntheticTransport.datagrams(video.packets(of: bytes, isKeyframe: isKeyframe)))
        }

        /// Returns once the desktop has begun to play, and its media has
        /// looked at the clock.
        func begun() async {
            for await _ in session.playing { break }
            await clock.looked()
        }
    }

    private typealias Play = Task<Result<DesktopMedia, LaunchError>, Never>

    /// How playing came out. A test that runs out of time cancels it, so
    /// that it ends.
    private static func outcome(of play: Play) async -> Result<DesktopMedia, LaunchError> {
        await withTaskCancellationHandler { await play.value } onCancel: { play.cancel() }
    }

    @Test func returnsOnceTheFirstPictureIsDecoded() async throws {
        var playing = Playing(holds: true)
        let returned = OSAllocatedUnfairLock(initialState: false)
        let play = playing.play()
        let result = Task { () -> Result<DesktopMedia, LaunchError> in
            let result = await Self.outcome(of: play)
            returned.withLock { $0 = true }
            return result
        }
        playing.sendPicture()
        // The picture has come whole, but nothing can be shown yet.
        await playing.log.wait(for: .asked(1))
        await playing.session.link.drained()
        await playing.clock.looked()
        #expect(!returned.withLock { $0 })
        playing.decoder.answer()
        let media = try await result.value.get()

        // Whoever shows the desktop has its newest picture at once.
        let shown = Shown()
        media.show { shown.show($0) }
        #expect(shown.all == [1])
        playing.sendPicture()
        await playing.log.wait(for: .asked(2))
        playing.decoder.answer()
        await shown.wait(for: 2)
        #expect(shown.all == [1, 2])
        #expect(playing.heard.all == [])
        #expect(playing.session.stops == 0)
        #expect(playing.session.plays == 1)
    }

    @Test func aSwitchIsConfirmedOnlyAfterTheNewPictureReachesTheApp() async throws {
        var playing = Playing()
        defer { playing.session.stop() }
        let play = playing.play(), link = playing.session.link
        playing.sendPicture()
        let media = try await Self.outcome(of: play).get()
        let (updates, send) = AsyncStream.makeStream(of: DesktopDisplays.self)
        var changes = updates.makeAsyncIterator()
        media.followDisplays { send.yield($0) }
        #expect(link.sent == [Data([1, 10])])
        playing.session.say(Data([1, 11, 1, 2, 1, 1, 65, 2, 1, 66]))
        #expect(await changes.next()?.active == 1)
        #expect(media.chooseDisplay(2))
        #expect(await changes.next()?.switching == 2)
        #expect(link.inputPaused)
        playing.session.say(Data([1, 13, 2, 0, 0, 0, 1, 1, 0, 0, 0, 2]))
        let shown = Shown()
        media.show { picture in
            #expect(link.inputPaused)
            #expect(link.sent.count == 2)
            shown.show(picture)
        }
        playing.sendPicture()
        let finished = await changes.next()
        #expect(shown.all == [1, 2])
        #expect(finished?.active == 2 && finished?.switching == nil)
        #expect(!link.inputPaused)
        #expect(link.sent == [Data([1, 10]), Data([1, 12, 2, 0, 0, 0, 1]), Data([1, 14, 2, 0, 0, 0, 1])])
    }

    @Test func anUnansweredDisplayChangeEndsEvenAPlayingDesktop() async throws {
        var playing = Playing()
        let play = playing.play(), link = playing.session.link
        playing.sendPicture()
        let media = try await Self.outcome(of: play).get()
        let shown = Shown()
        media.show { shown.show($0) }
        media.followDisplays { _ in }
        playing.session.say(Data([1, 11, 1, 2, 1, 1, 65, 2, 1, 66]))
        #expect(media.chooseDisplay(2))
        await playing.clock.looked()
        playing.clock.advance(by: .seconds(4))
        playing.sendPicture()
        await shown.wait(for: 2)
        await playing.clock.looked()
        playing.clock.advance(by: .milliseconds(3999))
        await playing.clock.looked()
        #expect(playing.session.reason == nil && link.inputPaused)
        playing.clock.advance(by: .milliseconds(1))
        for await _ in playing.heard.endings { break }
        #expect(playing.session.reason == .mediaFailed)
        #expect(link.hasFailed && link.inputPaused)
        #expect(!media.chooseDisplay(2))
    }

    @Test func keepsTheNewestPictureForWhoeverShowsItLater() async throws {
        var playing = Playing()
        let play = playing.play()
        playing.sendPicture()
        let media = try await Self.outcome(of: play).get()
        let watching = Shown()
        media.show { watching.show($0) }
        playing.sendPicture()
        playing.sendPicture()
        await watching.wait(for: 3)

        let first = Shown(), second = Shown()
        media.show { first.show($0) }
        #expect(first.all == [3])

        // Only the one given last is shown the pictures that follow.
        media.show { second.show($0) }
        #expect(second.all == [3])
        playing.sendPicture()
        await second.wait(for: 4)
        #expect(first.all == [3])

        // And none, once there is no one to show them.
        media.show(nil)
        playing.sendPicture()
        let third = Shown()
        media.show { third.show($0) }
        await third.wait(for: 5)
        #expect(second.all == [3, 4])
        #expect(first.all == [3])
        #expect(watching.all == [1, 2, 3])
    }

    @Test func throwsWhenTheDesktopEndsBeforeItsFirstPicture() async {
        var playing = Playing(holds: true)
        let play = playing.play()
        playing.sendPicture()
        await playing.log.wait(for: .asked(1))
        playing.session.end(.hostStopped)
        #expect(await Self.outcome(of: play).failure == .ended(.hostStopped))
        // The caller hears of it once, from the call.
        #expect(playing.heard.all == [])

        // Nothing is left running: a picture that comes late is not read.
        playing.decoder.answer()
        playing.sendPicture()
        #expect(playing.log.asked == [1])
        #expect(playing.session.link.sent == [])
    }

    @Test func throwsWhenTheDesktopHasAlreadyEnded() async {
        let playing = Playing()
        playing.session.end(.revoked)
        #expect(await Self.outcome(of: playing.play()).failure == .ended(.revoked))
        #expect(playing.heard.all == [])
        #expect(playing.session.plays == 0)
        // It asked for nothing.
        #expect(!playing.session.link.isAsked)
    }

    @Test func endsTheDesktopWhenCancelledBeforeItsFirstPicture() async {
        var playing = Playing(holds: true)
        let play = playing.play()
        await playing.begun()
        playing.sendPicture()
        await playing.log.wait(for: .asked(1))
        play.cancel()
        #expect(await Self.outcome(of: play).failure == .cancelled)
        #expect(playing.session.reason == .disconnected)
        #expect(playing.session.stops == 1)
        #expect(playing.heard.all == [])

        // The picture that was being decoded changes nothing when it comes.
        playing.decoder.answer()
        playing.sendPicture()
        #expect(playing.log.asked == [1])
        #expect(playing.heard.all == [])
    }

    @Test func endsTheDesktopWhenCancelledBeforeItBegins() async {
        let playing = Playing()
        let play = Task { [session = playing.session, decoder = playing.decoder, clock = playing.clock,
                           heard = playing.heard] () -> LaunchError? in
            // The task is cancelled before it gets this far.
            await Task.yield()
            while !Task.isCancelled { await Task.yield() }
            do throws(LaunchError) {
                _ = try await DesktopMedia.play(session, decoder: decoder, output: SyntheticSoundOutput(),
                                                            timing: clock.timing) { heard.ended($0) }
                return nil
            } catch {
                return error
            }
        }
        play.cancel()
        #expect(await play.value == .cancelled)
        #expect(playing.session.reason == .disconnected)
        #expect(playing.heard.all == [])
    }

    @Test func tellsOfAnEndingAfterTheFirstPicture() async throws {
        var playing = Playing()
        let play = playing.play()
        playing.sendPicture()
        _ = try await Self.outcome(of: play).get()
        #expect(playing.heard.all == [])
        playing.session.end(.endedByHost)
        #expect(playing.heard.all == [.endedByHost])
        // Only once, whatever follows.
        playing.session.end(.timedOut)
        playing.session.stop()
        #expect(playing.heard.all == [.endedByHost])
    }

    @Test func tellsOfNothingOnceTheDesktopIsStopped() async throws {
        var playing = Playing()
        let play = playing.play()
        playing.sendPicture()
        let media = try await Self.outcome(of: play).get()
        let shown = Shown()
        media.show { shown.show($0) }
        playing.session.stop()
        playing.sendPicture()
        playing.session.end(.timedOut)
        #expect(playing.heard.all == [])
        // The last picture stays for whoever shows the desktop.
        #expect(shown.all == [1])
        let later = Shown()
        media.show { later.show($0) }
        #expect(later.all == [1])
    }

    // MARK: The pointer

    private static let begin = Data([1, 4, 1]), stop = Data([1, 4, 0])

    /// The Mac's pointer is `across` and `down` the picture, in 65,535ths.
    private static func place(_ across: UInt16, _ down: UInt16) -> Data {
        Data([1, 5, 1] + [across, down].flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
    }

    /// The places something was given.
    private final class Places: Sendable {
        private let places = OSAllocatedUnfairLock(initialState: [PointerPlace]())

        func take(_ place: PointerPlace) { places.withLock { $0.append(place) } }
        var all: [PointerPlace] { places.withLock(\.self) }
    }

    /// A desktop that has shown its first picture.
    private func played() async throws -> (Playing, DesktopMedia) {
        var playing = Playing()
        let play = playing.play()
        playing.sendPicture()
        return (playing, try await Self.outcome(of: play).get())
    }

    private static let cursor = Data([1, 7, 3, 0, 0, 255, 255, 2, 0x12, 0x34, 0x56, 0x78, 7, 128, 4, 56])

    @Test func cursorRecordsIncludeTheDisplaySizeAndAllProcessedInputs() throws {
        let record = Self.cursor
        #expect(MediaMessage.localCursor.bytes == Data([1, 6]))
        #expect(DesktopCursor(record) == DesktopCursor(place: .shown(x: 0, y: 1), shape: .pointingHand,
                                                      visible: true, acknowledgedInputs: 0x12345678,
                                                      displayWidth: 1920, displayHeight: 1080))
        for n in 0..<record.count { #expect(DesktopCursor(record.prefix(n)) == nil) }
        for (index, value) in [(0, 2), (1, 5), (2, 2), (2, 4)] {
            var bad = record
            bad[index] = UInt8(value)
            #expect(DesktopCursor(bad) == nil)
        }
        for start in [12, 14] {
            var bad = record
            bad.replaceSubrange(start..<(start + 2), with: [0, 0])
            #expect(DesktopCursor(bad) == nil)
        }
        var future = record
        future[7] = 255
        future[2] = 1
        let hidden = try #require(DesktopCursor(future + Data([0])))
        #expect(hidden.shape == .arrow && !hidden.visible && hidden.place == .shown(x: 0, y: 1))
        future[2] = 0
        let elsewhere = try #require(DesktopCursor(future))
        #expect(elsewhere.place == .elsewhere && !elsewhere.visible)
    }

    @Test func cursorOptInCachesReportsAndAlsoDrivesZoomFollowing() async throws {
        var playing = Playing()
        let task = playing.play(localCursor: true)
        await playing.begun()
        #expect(playing.session.cursorRequest == Data([1, 6]))
        playing.session.say(Self.cursor)
        playing.sendPicture()
        let media = try await Self.outcome(of: task).get()
        let cursors = OSAllocatedUnfairLock(initialState: [DesktopCursor]())
        let places = Places()
        media.followCursor { cursor in cursors.withLock { $0.append(cursor) } }
        media.followPointer { places.take($0) }
        #expect(cursors.withLock { $0.count } == 1)
        var changed = Self.cursor
        changed[7] = 3
        playing.session.say(changed)
        #expect(cursors.withLock { $0.map(\.shape) } == [.pointingHand, .crosshair])
        #expect(places.all == [.shown(x: 0, y: 1)])
        media.followCursor(nil)
        changed[2] = 0
        playing.session.say(changed)
        #expect(places.all.last == .elsewhere)
        #expect(cursors.withLock { $0.count } == 2)
        #expect(playing.session.link.sent == [])
        playing.session.end(.timedOut)
        media.followCursor { _ in Issue.record("Cursor replayed after stop") }
    }

    @Test func oldHostsAndUnrequestedReportsNeverCreateAnOverlay() async throws {
        for requested in [false, true] {
            var playing = Playing()
            let task = playing.play(localCursor: requested)
            playing.sendPicture()
            let media = try await Self.outcome(of: task).get()
            #expect((playing.session.cursorRequest != nil) == requested)
            media.followCursor { _ in Issue.record("Unexpected cursor") }
            if !requested { playing.session.say(Self.cursor) }
            let places = Places()
            media.followPointer { places.take($0) }
            playing.session.say(Self.place(0, 0))
            #expect(places.all == [.shown(x: 0, y: 0)])
            #expect(playing.session.link.sent == [Self.begin])
        }
    }

    @Test func asksWhereThePointerIsOnlyForWhoeverWantsToKnow() async throws {
        let (playing, media) = try await played()
        // Nobody has asked, so the Mac isn't either, and what it says
        // anyway goes nowhere.
        #expect(playing.session.link.sent == [])
        playing.session.say(Self.place(1, 2))

        let places = Places()
        media.followPointer { places.take($0) }
        #expect(playing.session.link.sent == [Self.begin])
        #expect(places.all == [])
        playing.session.say(Self.place(0, 0xFFFF))
        playing.session.say(Self.place(0xFFFF, 0))
        playing.session.say(Data([1, 5, 0, 0, 0, 0, 0]))
        #expect(places.all == [.shown(x: 0, y: 1), .shown(x: 1, y: 0), .elsewhere])

        media.followPointer(nil)
        #expect(playing.session.link.sent == [Self.begin, Self.stop])
        // One that was already on its way.
        playing.session.say(Self.place(0, 0))
        #expect(places.all.count == 3)
        // There is nothing to stop twice.
        media.followPointer(nil)
        #expect(playing.session.link.sent == [Self.begin, Self.stop])
    }

    @Test func givesThePlacesOnlyToWhoeverAskedLast() async throws {
        let (playing, media) = try await played()
        let first = Places(), second = Places()
        media.followPointer { first.take($0) }
        playing.session.say(Self.place(0, 0))
        // The Mac is asked again, so that the second hears at once.
        media.followPointer { second.take($0) }
        #expect(playing.session.link.sent == [Self.begin, Self.begin])
        playing.session.say(Self.place(0xFFFF, 0xFFFF))
        #expect(first.all == [.shown(x: 0, y: 0)])
        #expect(second.all == [.shown(x: 1, y: 1)])
    }

    @Test func whoeverHearsAPlaceMayStopThere() async throws {
        let (playing, media) = try await played()
        let places = Places()
        media.followPointer {
            places.take($0)
            media.followPointer(nil)
        }
        playing.session.say(Self.place(0, 0))
        playing.session.say(Self.place(1, 1))
        #expect(places.all == [.shown(x: 0, y: 0)])
        #expect(playing.session.link.sent == [Self.begin, Self.stop])
    }

    /// Nothing the Mac says about its media ends the desktop or is taken
    /// for a place that it isn't.
    @Test func passesOverWhatElseTheMacSaysOfItsMedia() async throws {
        var (playing, media) = try await played()
        let places = Places(), shown = Shown()
        media.followPointer { places.take($0) }
        media.show { shown.show($0) }
        let others: [[UInt8]] = [[], [1], [1, 5], [1, 5, 1, 0, 0, 0], [2, 5, 1, 0, 0, 0, 0], [1, 5, 2, 0, 0, 0, 0],
                                 [1, 3, 0, 0, 0xEA, 0x60], [1, 200] + Array(repeating: 9, count: 1022)]
        for bytes in others { playing.session.say(Data(bytes)) }
        #expect(places.all == [])
        playing.sendPicture()
        await shown.wait(for: 2)
        #expect(playing.session.reason == nil)
        playing.session.say(Self.place(0, 0))
        #expect(places.all == [.shown(x: 0, y: 0)])
    }

    /// A Mac that doesn't know how to say never answers, and the desktop
    /// goes on.
    @Test func goesOnWithAMacThatNeverSaysWhereItsPointerIs() async throws {
        var (playing, media) = try await played()
        let places = Places(), shown = Shown()
        media.followPointer { places.take($0) }
        media.show { shown.show($0) }
        for number in 2...4 {
            playing.sendPicture()
            await shown.wait(for: UInt32(number))
        }
        #expect(places.all == [])
        #expect(playing.session.link.sent == [Self.begin])
        #expect(playing.session.reason == nil)
    }

    @Test func nobodyHearsOfThePointerOnceTheDesktopHasEnded() async throws {
        let (playing, media) = try await played()
        let places = Places()
        media.followPointer { places.take($0) }
        playing.session.end(.hostStopped)
        playing.session.say(Self.place(0, 0))
        #expect(places.all == [])
        #expect(playing.heard.all == [.hostStopped])
        // Stopping then does no harm.
        media.followPointer(nil)
    }

    /// Whatever a session still passes on.
    @Test func aStoppedReceiverPassesNoPlaceOn() {
        let receiver = MediaReceiver(codec: .h264, over: SyntheticTransport()) { _ in }
        let places = Places()
        receiver.followPointer { places.take($0) }
        receiver.receive(Self.place(0, 0))
        receiver.stop()
        receiver.receive(Self.place(1, 1))
        #expect(places.all == [.shown(x: 0, y: 0)])
    }

    @Test func givesUpADesktopWhosePicturesNeverCome() async {
        let playing = Playing()
        let play = playing.play()
        await playing.begun()
        // The Mac is asked for a keyframe each second until the tenth.
        for _ in 0..<9 {
            playing.clock.advance(by: .seconds(1))
            await playing.clock.looked()
            #expect(playing.session.reason == nil)
        }
        playing.clock.advance(by: .seconds(1))
        #expect(await Self.outcome(of: play).failure == .ended(.mediaFailed))
        #expect(playing.heard.all == [])
        #expect(playing.session.link.sent.count == 9)
    }

    @Test func tellsOfADesktopWhosePicturesStop() async throws {
        var playing = Playing()
        let play = playing.play()
        playing.sendPicture()
        _ = try await Self.outcome(of: play).get()
        // The media sees the picture before the clock moves.
        await playing.clock.looked()
        for _ in 0..<4 {
            playing.clock.advance(by: .seconds(1))
            await playing.clock.looked()
            #expect(playing.heard.all == [])
        }
        playing.clock.advance(by: .seconds(1))
        for await reason in playing.heard.endings {
            #expect(reason == .mediaFailed)
            break
        }
        #expect(playing.heard.all == [.mediaFailed])
    }
}

private extension Result {
    var failure: Failure? {
        if case .failure(let failure) = self { failure } else { nil }
    }
}
