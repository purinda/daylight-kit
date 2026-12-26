import DaylightDirect
import Foundation
import os

/// Decodes a stream's pictures in order, on a queue of its own, so that a
/// slow or stuck decoder holds up neither the link nor what the Mac is told.
///
/// At most ``mostWaiting`` pictures wait for the decoder, which has at most
/// ``mostDecoding`` at once. A picture that finds no room makes those
/// waiting useless: they are dropped with it, and nothing more is decoded
/// until a keyframe. A keyframe needs none of those waiting, and replaces
/// them. Once the decoder can't decode a picture, those that follow it are
/// dropped, and the next keyframe sets the decoder up afresh.
///
/// So a Mac can make a device hold eleven compressed pictures here at most,
/// besides those the decoder has made of them.
final class DecodingQueue: @unchecked Sendable {
    /// About 133 ms of pictures at 60 a second.
    static let mostWaiting = 8
    /// The hardware decodes in stages. Three pictures at once take as long
    /// each as one alone, and more than three come out no faster.
    static let mostDecoding = 3

    struct Counts: Equatable, Sendable {
        /// Pictures that were decoded and shown.
        var decoded = 0
        /// Pictures that the decoder couldn't decode.
        var refused = 0
        /// Pictures that were never shown for another reason: they followed
        /// one that wasn't, found no room, were replaced by a keyframe, or
        /// were waiting when the desktop ended.
        var discarded = 0
        /// Times a picture found no room among those waiting.
        var overflows = 0
        /// Decoding has stopped, and goes on only when a keyframe that came
        /// afterwards has been decoded.
        var awaitsKeyframe = false
    }

    private struct State {
        var waiting: [EncodedPicture] = []
        /// Pictures the decoder has been given, since it was last reset,
        /// and hasn't answered for.
        var decoding = 0
        /// A turn at the waiting pictures is due, or is being taken.
        var hasTurn = false
        /// Arriving pictures are dropped until a keyframe.
        var needsKeyframe = false
        /// How many times decoding has stopped.
        var halts = 0
        /// How many times the decoder has been reset.
        var resets = 0
        /// The newest picture the decoder has been given.
        var given: UInt32?
        /// The newest picture shown.
        var shown: UInt32?
        var stopped = false
        var counts = Counts()
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        var trace: MediaDiagnostics?
        #endif

        mutating func dropWaiting() {
            #if DAYLIGHT_SESSION_DIAGNOSTICS
            // A newly admitted keyframe always clears the old queue first.
            if let first = waiting.first, first.isKeyframe { trace?.record(.discarded, picture: first.number) }
            #endif
            counts.discarded += waiting.count
            waiting.removeAll()
        }

        mutating func halt() {
            halts += 1
            counts.awaitsKeyframe = true
        }
    }

    private enum Answer {
        case show(DecodedPicture)
        /// The decoder couldn't decode a picture. `newest` is the newest
        /// that was lost with it.
        case refused(newest: UInt32)
        /// For a picture that no longer matters.
        case late
    }

    private let decoder: any PictureDecoder
    private let show: @Sendable (DecodedPicture) -> Void
    private let halted: @Sendable (UInt32) -> Void
    private let queue = DispatchQueue(label: "app.daylight.kit.media.decode", qos: .userInteractive)
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `show` is given each decoded picture in turn, on the decoding queue.
    /// `halted` is told the number of the picture at which decoding stops:
    /// one that found no room, or the newest the decoder had been given when
    /// it couldn't decode one. Decoding goes on only from a keyframe newer
    /// than that. It is called on the decoding queue, or by whoever gave the
    /// picture.
    init(decoder: any PictureDecoder, show: @escaping @Sendable (DecodedPicture) -> Void,
         halted: @escaping @Sendable (UInt32) -> Void) {
        self.decoder = decoder
        self.show = show
        self.halted = halted
    }

    #if DAYLIGHT_SESSION_DIAGNOSTICS
    func traceKeyframes(in diagnostics: MediaDiagnostics) {
        state.withLock { $0.trace = diagnostics }
    }
    #endif

    var counts: Counts { state.withLock(\.counts) }

    /// Takes the next whole picture, in the order the stream gives them.
    /// It never waits for the decoder.
    func take(_ picture: EncodedPicture) {
        let (turn, dropped) = state.withLock { state -> (Bool, UInt32?) in
            guard !state.stopped else { return (false, nil) }
            if picture.isKeyframe {
                #if DAYLIGHT_SESSION_DIAGNOSTICS
                state.trace?.record(.assembled, picture: picture.number)
                #endif
                state.dropWaiting()
                state.needsKeyframe = false
            } else if state.needsKeyframe {
                state.counts.discarded += 1
                return (false, nil)
            } else if state.waiting.count >= Self.mostWaiting {
                state.dropWaiting()
                state.counts.discarded += 1
                state.counts.overflows += 1
                #if DAYLIGHT_SESSION_DIAGNOSTICS
                state.trace?.record(.overflow, picture: picture.number)
                #endif
                state.needsKeyframe = true
                state.halt()
                return (false, picture.number)
            }
            state.waiting.append(picture)
            defer { state.hasTurn = true }
            return (!state.hasTurn, nil)
        }
        if turn { queue.async { self.giveWaiting() } }
        if let dropped { halted(dropped) }
    }

    /// Nothing is shown after this, except a picture already on its way.
    /// It never waits for the decoder, which lets go of the hardware once it
    /// is done with what it has.
    func stop() {
        let stopping = state.withLock { state in
            defer { state.stopped = true }
            state.dropWaiting()
            return !state.stopped
        }
        if stopping { queue.async { [decoder] in decoder.reset() } }
    }

    // MARK: On the queue

    /// Gives the decoder as many waiting pictures as it has room for.
    private func giveWaiting() {
        while let (picture, halts, resets) = next() {
            let (number, isKeyframe) = (picture.number, picture.isKeyframe)
            // A decoder that never answers must not keep this alive.
            decoder.decode(picture) { [weak self] decoded in
                guard let self else { return }
                queue.async { self.answered(number, isKeyframe, halts, resets, decoded) }
            }
        }
    }

    private func next() -> (EncodedPicture, halts: Int, resets: Int)? {
        state.withLock { state in
            guard !state.stopped, state.decoding < Self.mostDecoding, !state.waiting.isEmpty else {
                state.hasTurn = false
                return nil
            }
            state.decoding += 1
            let picture = state.waiting.removeFirst()
            state.given = picture.number
            return (picture, state.halts, state.resets)
        }
    }

    /// The decoder has answered for the picture `number`, which it was given
    /// after so many `halts` and `resets`.
    private func answered(_ number: UInt32, _ isKeyframe: Bool, _ halts: Int, _ resets: Int,
                          _ decoded: DecodedPicture?) {
        let (answer, turn) = state.withLock { state -> (Answer, Bool) in
            // A picture that followed one the decoder couldn't decode.
            guard !state.stopped, resets == state.resets else {
                #if DAYLIGHT_SESSION_DIAGNOSTICS
                if isKeyframe { state.trace?.record(.discarded, picture: number) }
                #endif
                return (.late, false)
            }
            state.decoding -= 1
            let answer = Self.answer(decoded, number, isKeyframe, halts, &state)
            #if DAYLIGHT_SESSION_DIAGNOSTICS
            if isKeyframe {
                switch answer {
                case .show: state.trace?.record(.decoded, picture: number)
                case .refused: state.trace?.record(.refused, picture: number)
                case .late: state.trace?.record(.discarded, picture: number)
                }
            }
            #endif
            let turn = !state.hasTurn && !state.waiting.isEmpty
            if turn { state.hasTurn = true }
            return (answer, turn)
        }
        switch answer {
        case .show(let picture): show(picture)
        case .refused(let newest):
            decoder.reset()
            halted(newest)
        case .late: break
        }
        if turn { giveWaiting() }
    }

    private static func answer(_ decoded: DecodedPicture?, _ number: UInt32, _ isKeyframe: Bool, _ halts: Int,
                               _ state: inout State) -> Answer {
        guard let decoded else {
            state.counts.refused += 1
            state.halt()
            // Whatever the decoder still has is lost with this picture: it
            // needs it, or is a keyframe that the reset takes with it.
            let newest = state.given.map { $0.isNewer(than: number) ? $0 : number } ?? number
            state.resets += 1
            state.counts.discarded += state.decoding
            state.decoding = 0
            // So do those waiting, unless a keyframe leads them.
            if state.waiting.first?.isKeyframe != true {
                state.dropWaiting()
                state.needsKeyframe = true
            }
            return .refused(newest: newest)
        }
        // The decoder answers in the order it was asked. If it ever didn't,
        // an older picture would not follow a newer one onto the screen.
        if let shown = state.shown, !decoded.number.isNewer(than: shown) {
            state.counts.discarded += 1
            return .late
        }
        state.shown = decoded.number
        state.counts.decoded += 1
        if isKeyframe, halts == state.halts { state.counts.awaitsKeyframe = false }
        return .show(decoded)
    }
}
