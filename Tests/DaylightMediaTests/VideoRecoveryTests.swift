import Foundation
import os
import Testing
@testable import DaylightMedia

@Suite struct VideoRecoveryTests {
    /// A recovery that began at a time of the test's own, and what it has
    /// asked the Mac since.
    private struct Recovering {
        let recovery: VideoRecovery
        private let start = ContinuousClock.now
        private let asked = OSAllocatedUnfairLock(initialState: [MediaMessage]())

        init() {
            recovery = VideoRecovery(at: start) { [asked] message in asked.withLock { $0.append(message) } }
        }

        func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }

        /// The numbers it has asked for a keyframe with since this was last
        /// read.
        func requests() -> [UInt32?] {
            asked.withLock { asked in
                defer { asked = [] }
                return asked.map { if case .keyframeRequest(let newest) = $0 { newest } else { nil } }
            }
        }

        /// A packet of a picture that follows the others.
        func video(_ newest: UInt32?, needsKeyframe: Bool = false, passedAny: Bool = true, at time: Int) {
            recovery.videoCame(newest: newest, needsKeyframe: needsKeyframe, passedAny: passedAny, at: at(time))
        }

        func check(decoded: Int = 0, awaitsKeyframe: Bool = false, at time: Int) -> Bool {
            recovery.check(decoded: decoded, awaitsKeyframe: awaitsKeyframe, at: at(time))
        }
    }

    @Test func asksForNothingWhilePicturesCome() {
        let recovering = Recovering()
        for time in stride(from: 0, to: 900, by: 10) {
            recovering.video(UInt32(time / 10), at: time)
            #expect(recovering.check(decoded: time / 10 + 1, at: time))
        }
        #expect(recovering.requests() == [])
    }

    /// Nothing can be made of the first packets until the keyframe they are
    /// part of is whole.
    @Test func givesTheFirstKeyframeTimeToCome() {
        let recovering = Recovering()
        for time in [50, 150, 349] { recovering.video(1, needsKeyframe: true, passedAny: false, at: time) }
        #expect(recovering.requests() == [])
        recovering.video(2, needsKeyframe: true, passedAny: false, at: 350)
        #expect(recovering.requests() == [2])
    }

    @Test func asksAtOnceWhenAPictureIsLost() {
        let recovering = Recovering()
        recovering.video(4, at: 20)
        recovering.video(9, needsKeyframe: true, at: 40)
        #expect(recovering.requests() == [9])
        // Once is enough for a while, however many packets say the same.
        for time in stride(from: 41, to: 290, by: 3) { recovering.video(10, needsKeyframe: true, at: time) }
        #expect(recovering.requests() == [])
        recovering.video(11, needsKeyframe: true, at: 290)
        #expect(recovering.requests() == [11])
        recovering.video(12, at: 600)
        #expect(recovering.requests() == [])
    }

    @Test func asksAtOnceWhenDecodingStops() {
        let recovering = Recovering()
        recovering.video(7, at: 10)
        recovering.recovery.decodingHalted(at: 7, now: recovering.at(12))
        // The picture came whole, so only a later keyframe is an answer.
        #expect(recovering.requests() == [8])
    }

    @Test(arguments: [
        (5, 7, 8), (5, 5, 6), (5, 3, 5), (nil, 4, 5), (5, nil, 5), (nil, nil, nil),
        // Numbers wrap.
        (.max, .max, 0), (.max - 1, .max, 0), (2, .max, 2), (.max, 1, 2),
    ] as [(UInt32?, UInt32?, UInt32?)])
    func asksWithTheLaterOfTheNewestPictureAndTheOneAfterDecodingStopped(_ newest: UInt32?, _ halted: UInt32?,
                                                                        _ asked: UInt32?) {
        let recovering = Recovering()
        recovering.video(newest, at: 0)
        if let halted {
            recovering.recovery.decodingHalted(at: halted, now: recovering.at(1))
        } else {
            recovering.video(newest, needsKeyframe: true, at: 1)
        }
        #expect(recovering.requests() == [asked])
    }

    @Test func remembersTheNewestPictureThatDecodingStoppedAt() {
        let recovering = Recovering()
        recovering.video(3, at: 0)
        recovering.recovery.decodingHalted(at: 9, now: recovering.at(1))
        recovering.recovery.decodingHalted(at: 6, now: recovering.at(300))
        #expect(recovering.requests() == [10, 10])
    }

    /// The Mac may not have heard, or its keyframe may have been lost.
    @Test func asksAgainWhilePicturesComeThatCannotBeDecoded() {
        let recovering = Recovering()
        recovering.video(7, at: 10)
        recovering.recovery.decodingHalted(at: 7, now: recovering.at(12))
        recovering.video(8, at: 100)
        #expect(recovering.check(decoded: 1, awaitsKeyframe: true, at: 100))
        #expect(recovering.check(decoded: 1, awaitsKeyframe: true, at: 200))
        #expect(recovering.requests() == [8])
        #expect(recovering.check(decoded: 1, awaitsKeyframe: true, at: 300))
        #expect(recovering.requests() == [8])
        recovering.video(9, at: 310)
        #expect(recovering.check(decoded: 1, awaitsKeyframe: true, at: 550))
        #expect(recovering.requests() == [9])
        // No more of them have come since.
        #expect(recovering.check(decoded: 1, awaitsKeyframe: true, at: 900))
        #expect(recovering.requests() == [])
    }

    @Test func asksAgainWhilePacketsComeThatMakeNoPicture() {
        let recovering = Recovering()
        recovering.video(9, needsKeyframe: true, at: 0)
        recovering.video(9, needsKeyframe: true, at: 100)
        #expect(recovering.check(decoded: 1, at: 200))
        #expect(recovering.requests() == [9])
        #expect(recovering.check(decoded: 1, at: 250))
        #expect(recovering.requests() == [9])
        // A keyframe came whole.
        recovering.video(12, at: 300)
        #expect(recovering.check(decoded: 2, at: 600))
        #expect(recovering.requests() == [])
    }

    @Test func forgetsWhereDecodingStoppedOnceItGoesOn() {
        let recovering = Recovering()
        recovering.video(7, at: 10)
        recovering.recovery.decodingHalted(at: 20, now: recovering.at(12))
        #expect(recovering.requests() == [21])
        recovering.video(8, at: 100)
        #expect(recovering.check(decoded: 2, awaitsKeyframe: false, at: 400))
        #expect(recovering.requests() == [])
        recovering.video(9, needsKeyframe: true, at: 500)
        #expect(recovering.requests() == [9])
    }

    /// The keyframe sent in answer can be lost whole, so that nothing comes
    /// to say so.
    @Test func asksEverySecondWhileNoPictureIsDecoded() {
        let recovering = Recovering()
        for time in stride(from: 100, through: 4900, by: 100) {
            #expect(recovering.check(at: time))
            #expect(recovering.requests() == ([1000, 2000, 3000, 4000].contains(time) ? [nil] : []), "At \(time)")
        }
    }

    @Test func countsFromTheLastPictureDecoded() {
        let recovering = Recovering()
        recovering.video(3, at: 0)
        #expect(recovering.check(decoded: 3, at: 700))
        #expect(recovering.check(decoded: 3, at: 1600))
        #expect(recovering.requests() == [])
        #expect(recovering.check(decoded: 3, at: 1700))
        #expect(recovering.requests() == [3])
    }

    /// A second after the last request, whatever it was made for.
    @Test func asksASecondAfterItLastAsked() {
        let recovering = Recovering()
        recovering.video(3, at: 0)
        #expect(recovering.check(decoded: 1, at: 100))
        recovering.video(8, needsKeyframe: true, at: 700)
        #expect(recovering.requests() == [8])
        for time in stride(from: 800, to: 1700, by: 100) { #expect(recovering.check(decoded: 1, at: time)) }
        #expect(recovering.requests() == [])
        #expect(recovering.check(decoded: 1, at: 1700))
        #expect(recovering.requests() == [8])
    }

    @Test func givesUpTenSecondsAfterItBeganWithoutAPicture() {
        let recovering = Recovering()
        recovering.video(3, needsKeyframe: true, at: 5000)
        #expect(recovering.check(at: 9999))
        #expect(!recovering.check(at: 10_000))
    }

    @Test func givesUpFiveSecondsAfterTheLastPicture() {
        let recovering = Recovering()
        #expect(recovering.check(decoded: 1, at: 9000))
        #expect(recovering.check(decoded: 1, at: 13_999))
        #expect(recovering.check(decoded: 2, at: 14_000))
        #expect(recovering.check(decoded: 2, at: 18_999))
        #expect(!recovering.check(decoded: 2, at: 19_000))
    }

    @Test func countsFromWhenTheDesktopBegins() {
        let recovering = Recovering()
        recovering.recovery.begin(at: recovering.at(3000))
        #expect(recovering.check(at: 3900))
        #expect(recovering.requests() == [])
        #expect(recovering.check(at: 4000))
        #expect(recovering.requests() == [nil])
        #expect(recovering.check(at: 12_999))
        #expect(!recovering.check(at: 13_000))
    }
}
