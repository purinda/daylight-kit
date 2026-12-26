@testable import DaylightDirect
import Foundation
import Testing
@testable import DaylightMedia

@Suite(.timeLimit(.minutes(1))) struct DecodingQueueTests {
    private struct Decoding {
        let log = DecodingLog()
        let decoder: SyntheticDecoder
        let queue: DecodingQueue

        init(holds: Bool = true, refuses: Set<UInt32> = []) {
            decoder = SyntheticDecoder(log, holds: holds, refuses: refuses)
            queue = DecodingQueue(decoder: decoder, show: { [log] in log.add(.shown($0.number)) },
                                  halted: { [log] in log.add(.halted($0)) })
        }

        /// Gives the pictures numbered `numbers`, of which `keyframes` are
        /// keyframes.
        func take(_ numbers: ClosedRange<UInt32>, keyframes: Set<UInt32> = []) {
            for number in numbers { queue.take(DecodingQueueTests.picture(number, isKeyframe: keyframes.contains(number))) }
        }

        /// A keyframe and the two pictures after it, which the decoder has
        /// by the time this returns.
        func fillDecoder() async {
            take(1...3, keyframes: [1])
            await log.wait(for: .asked(3))
        }

        /// Ends the desktop, and returns once the decoder has let go.
        func end() async {
            queue.stop()
            await log.wait(for: .reset)
        }
    }

    private static func picture(_ number: UInt32, isKeyframe: Bool = false) -> EncodedPicture {
        EncodedPicture(bytes: Data([UInt8(truncatingIfNeeded: number)]), number: number, isKeyframe: isKeyframe,
                       ticks: number &* 1500)
    }

    #if DAYLIGHT_SESSION_DIAGNOSTICS
    @Test func tracesOnlyWholeKeyframesAndTheirFatesAcrossOverflow() async throws {
        let decoding = Decoding(refuses: [13])
        let media = MediaDiagnostics(traceKeyframes: true)
        decoding.queue.traceKeyframes(in: media)
        await decoding.fillDecoder()
        // Keyframe 4 is still waiting when 12 fills the queue past its limit.
        decoding.take(4...12, keyframes: [4])
        decoding.decoder.answer(count: 3)
        await decoding.log.wait(for: .shown(3))
        decoding.take(13...13, keyframes: [13])
        await decoding.log.wait(for: .asked(13))
        decoding.decoder.answer()
        await decoding.log.wait(for: .halted(13))
        await decoding.end()
        let trace = try #require(media.summary(at: .now).keyframeTrace)
        #expect(trace.map(\.kind) == [.assembled, .assembled, .discarded, .overflow, .decoded, .assembled, .refused])
        #expect(trace.map(\.picture) == [1, 4, 4, 12, 1, 13, 13])
    }
    #endif

    @Test func showsPicturesInTheOrderTheyCome() async {
        let decoding = Decoding(holds: false)
        // A few at a time, as fast as the decoder answers. None is waiting
        // when the second keyframe comes.
        for first in stride(from: 1 as UInt32, to: 200, by: 5) {
            decoding.take(first...first + 4, keyframes: [1, 91])
            await decoding.log.wait(for: .shown(first + 4))
        }
        #expect(decoding.log.shown == Array(1...200))
        #expect(decoding.queue.counts == DecodingQueue.Counts(decoded: 200))
    }

    @Test func givesTheDecoderThreePicturesAtOnce() async {
        let decoding = Decoding()
        decoding.take(1...6, keyframes: [1])
        await decoding.log.wait(for: .asked(3))
        decoding.decoder.answer()
        await decoding.log.wait(for: .asked(4))
        #expect(decoding.log.all == [.asked(1), .asked(2), .asked(3), .shown(1), .asked(4)])
        decoding.decoder.answer(count: 2)
        await decoding.log.wait(for: .asked(6))
        decoding.decoder.answer(count: 3)
        await decoding.log.wait(for: .shown(6))
        #expect(decoding.log.shown == Array(1...6))
        #expect(decoding.log.asked == Array(1...6))
    }

    @Test func dropsThePicturesWaitingWhenOneFindsNoRoom() async {
        let decoding = Decoding()
        await decoding.fillDecoder()
        // As many as may wait, and one more.
        decoding.take(4...11)
        #expect(decoding.queue.counts == DecodingQueue.Counts())
        decoding.take(12...12)
        #expect(decoding.log.halted == [12])
        #expect(decoding.queue.counts == DecodingQueue.Counts(discarded: 9, overflows: 1, awaitsKeyframe: true))
        // Those that follow are of no use either.
        decoding.take(13...14)
        #expect(decoding.queue.counts.discarded == 11)

        // What the decoder had came before them all.
        decoding.decoder.answer(count: 3)
        await decoding.log.wait(for: .shown(3))
        #expect(decoding.queue.counts.awaitsKeyframe)
        decoding.take(15...16, keyframes: [15])
        await decoding.log.wait(for: .asked(16))
        decoding.decoder.answer(count: 2)
        await decoding.log.wait(for: .shown(16))
        #expect(decoding.queue.counts == DecodingQueue.Counts(decoded: 5, discarded: 11, overflows: 1))
        await decoding.end()
        #expect(decoding.log.shown == [1, 2, 3, 15, 16])
        #expect(decoding.log.asked == [1, 2, 3, 15, 16])
        #expect(decoding.log.halted == [12])
        // The decoder itself went on working.
        #expect(decoding.log.resets == 1)
    }

    @Test func aKeyframeReplacesThePicturesWaiting() async {
        let decoding = Decoding()
        await decoding.fillDecoder()
        decoding.take(4...8, keyframes: [7])
        #expect(decoding.queue.counts.discarded == 3)
        decoding.decoder.answer(count: 3)
        await decoding.log.wait(for: .asked(8))
        decoding.decoder.answer(count: 2)
        await decoding.log.wait(for: .shown(8))
        #expect(decoding.log.shown == [1, 2, 3, 7, 8])
        #expect(decoding.log.asked == [1, 2, 3, 7, 8])
        #expect(decoding.queue.counts == DecodingQueue.Counts(decoded: 5, discarded: 3))
        #expect(decoding.log.halted == [])
    }

    @Test func dropsWhatFollowsAPictureThatCannotBeDecoded() async {
        let decoding = Decoding(refuses: [2])
        await decoding.fillDecoder()
        decoding.take(4...5)
        decoding.decoder.answer()
        await decoding.log.wait(for: .asked(4))
        decoding.decoder.answer()
        // The newest of those lost with the second.
        await decoding.log.wait(for: .halted(4))
        // The two that the decoder had, and the one waiting.
        #expect(decoding.queue.counts == DecodingQueue.Counts(decoded: 1, refused: 1, discarded: 3, awaitsKeyframe: true))
        #expect(decoding.log.resets == 1)

        // The decoder answers for what it had, which no longer matters.
        decoding.decoder.answer(count: 2)
        decoding.take(6...8, keyframes: [7])
        await decoding.log.wait(for: .asked(8))
        #expect(decoding.queue.counts.awaitsKeyframe)
        decoding.decoder.answer(count: 2)
        await decoding.log.wait(for: .shown(8))
        #expect(decoding.queue.counts == DecodingQueue.Counts(decoded: 3, refused: 1, discarded: 4))
        await decoding.end()
        #expect(decoding.log.all == [.asked(1), .asked(2), .asked(3), .shown(1), .asked(4), .reset, .halted(4),
                                     .asked(7), .asked(8), .shown(7), .shown(8), .reset])
    }

    /// A keyframe that was waiting needs nothing of the picture that
    /// couldn't be decoded.
    @Test func decodesAWaitingKeyframeAfterAPictureThatCannotBe() async {
        let decoding = Decoding(refuses: [1])
        await decoding.fillDecoder()
        decoding.take(4...6, keyframes: [5])
        decoding.decoder.answer()
        await decoding.log.wait(for: .asked(6))
        #expect(decoding.queue.counts == DecodingQueue.Counts(refused: 1, discarded: 3, awaitsKeyframe: true))
        // The two it had before are answered for first.
        decoding.decoder.answer(count: 4)
        await decoding.log.wait(for: .shown(6))
        #expect(decoding.queue.counts == DecodingQueue.Counts(decoded: 2, refused: 1, discarded: 3))
        #expect(decoding.log.all == [.asked(1), .asked(2), .asked(3), .reset, .halted(3), .asked(5), .asked(6),
                                     .shown(5), .shown(6)])
    }

    /// A keyframe that the decoder had is lost with the picture before it.
    /// Whoever asks the Mac for another has to know that, since the Mac
    /// takes a keyframe it has sent for the answer.
    @Test func losesAKeyframeTheDecoderHadWithThePictureBeforeIt() async {
        let decoding = Decoding(refuses: [2, 5])
        decoding.take(1...2, keyframes: [1])
        await decoding.log.wait(for: .asked(2))
        decoding.take(3...3, keyframes: [3])
        await decoding.log.wait(for: .asked(3))
        decoding.decoder.answer(count: 2)
        await decoding.log.wait(for: .halted(3))
        #expect(decoding.queue.counts == DecodingQueue.Counts(decoded: 1, refused: 1, discarded: 1, awaitsKeyframe: true))
        // The decoder's answer for it no longer matters.
        decoding.decoder.answer()
        decoding.take(4...5, keyframes: [4])
        await decoding.log.wait(for: .asked(5))
        decoding.decoder.answer(count: 2)
        // Nothing else was lost with the fifth.
        await decoding.log.wait(for: .halted(5))
        #expect(decoding.log.shown == [1, 4])
        #expect(decoding.log.halted == [3, 5])
    }

    /// The decoder has room again for three once it has been reset,
    /// whatever it still owes an answer for.
    @Test func givesAResetDecoderThreePicturesAtOnce() async {
        let decoding = Decoding(refuses: [1])
        await decoding.fillDecoder()
        decoding.decoder.answer()
        await decoding.log.wait(for: .halted(3))
        decoding.take(4...8, keyframes: [4])
        await decoding.log.wait(for: .asked(6))
        // Answers for the two from before leave no more room.
        decoding.decoder.answer(count: 2)
        decoding.decoder.answer()
        await decoding.log.wait(for: .asked(7))
        #expect(decoding.log.all == [.asked(1), .asked(2), .asked(3), .reset, .halted(3), .asked(4), .asked(5),
                                     .asked(6), .shown(4), .asked(7)])
    }

    /// A keyframe that the decoder was given before decoding stopped
    /// doesn't end the wait for one.
    @Test func awaitsAKeyframeFromAfterDecodingStopped() async {
        let decoding = Decoding()
        await decoding.fillDecoder()
        decoding.take(4...12)
        decoding.decoder.answer(count: 3)
        await decoding.log.wait(for: .shown(3))
        #expect(decoding.queue.counts.awaitsKeyframe)
        decoding.take(13...13, keyframes: [13])
        await decoding.log.wait(for: .asked(13))
        decoding.decoder.answer()
        await decoding.log.wait(for: .shown(13))
        #expect(!decoding.queue.counts.awaitsKeyframe)
    }

    @Test func neverShowsAnOlderPictureAfterANewerOne() async {
        let decoding = Decoding()
        await decoding.fillDecoder()
        decoding.decoder.answer(1)
        decoding.decoder.answer(3)
        decoding.decoder.answer(2)
        decoding.take(4...4)
        await decoding.log.wait(for: .asked(4))
        decoding.decoder.answer()
        await decoding.log.wait(for: .shown(4))
        #expect(decoding.log.shown == [1, 3, 4])
        #expect(decoding.queue.counts == DecodingQueue.Counts(decoded: 3, discarded: 1))
    }

    @Test func showsNothingOnceStopped() async throws {
        let decoding = Decoding()
        await decoding.fillDecoder()
        decoding.take(4...5)
        decoding.decoder.answer()
        await decoding.log.wait(for: .shown(1))
        await decoding.end()
        decoding.queue.stop()
        decoding.decoder.answer(count: 3)
        decoding.take(6...7, keyframes: [6])
        try await Task.sleep(for: .milliseconds(100))
        #expect(decoding.log.all == [.asked(1), .asked(2), .asked(3), .shown(1), .asked(4), .reset])
        #expect(decoding.queue.counts == DecodingQueue.Counts(decoded: 1, discarded: 1))
    }

    /// The system's decoder can take as long as it likes over a picture.
    @Test func neverWaitsForTheDecoder() async {
        final class StuckDecoder: PictureDecoder, @unchecked Sendable {
            let log: DecodingLog
            let free = DispatchSemaphore(value: 0)
            init(_ log: DecodingLog) { self.log = log }

            func decode(_ picture: EncodedPicture, done: @escaping @Sendable (DecodedPicture?) -> Void) {
                log.add(.asked(picture.number))
                free.wait()
            }

            func reset() { log.add(.reset) }
        }
        let log = DecodingLog(), decoder = StuckDecoder(log)
        let queue = DecodingQueue(decoder: decoder, show: { _ in }, halted: { log.add(.halted($0)) })
        queue.take(Self.picture(1, isKeyframe: true))
        await log.wait(for: .asked(1))
        for number in 2...10 as ClosedRange<UInt32> { queue.take(Self.picture(number)) }
        #expect(log.halted == [10])
        queue.stop()
        #expect(log.all == [.asked(1), .halted(10)])
        decoder.free.signal()
        await log.wait(for: .reset)
        #expect(log.asked == [1])
    }

    /// A decoder that never answers keeps nothing else alive.
    @Test func isLetGoOfWithPicturesInTheDecoder() async throws {
        let log = DecodingLog(), decoder = SyntheticDecoder(log, holds: true)
        weak var queue: DecodingQueue?
        do {
            let made = DecodingQueue(decoder: decoder, show: { log.add(.shown($0.number)) }, halted: { _ in })
            made.take(Self.picture(1, isKeyframe: true))
            await log.wait(for: .asked(1))
            queue = made
        }
        // Its turn at the waiting pictures ends a moment after the decoder is asked.
        for _ in 0..<200 where queue != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(queue == nil)
        decoder.answer()
        #expect(log.all == [.asked(1)])
    }
}
