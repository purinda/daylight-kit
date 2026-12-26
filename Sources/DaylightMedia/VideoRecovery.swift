import Foundation

/// Gets a desktop's pictures going again when they stop, by asking the Mac
/// for a keyframe, and says when to give up.
///
/// Only a picture that the decoder decodes is progress. Packets, sound, and
/// pictures that are lost or can't be decoded are not, so a desktop never
/// goes on taking input behind a picture that has stopped.
///
/// One queue uses it, and tells it the time.
final class VideoRecovery: @unchecked Sendable {
    typealias Instant = ContinuousClock.Instant

    struct Timing: Sendable {
        /// The least time between two requests. The Mac sends no more
        /// keyframes than one in this long either.
        var interval: Duration = .milliseconds(250)
        /// Time to allow for reordering if the three-picture window
        /// hasn't filled. A still desktop may send only four per second.
        var reorder: Duration = .milliseconds(100)
        /// How long after the first packet of video the first keyframe has
        /// to come whole, before it is asked for again.
        var startup: Duration = .milliseconds(300)
        /// How long pictures may stop before a keyframe is asked for though
        /// nothing arrives to prompt it, and how long after any request it
        /// is asked for again. The Mac takes a request for answered for half
        /// a second after its last keyframe left, so this is longer.
        var stall: Duration = .seconds(1)
        /// How long the first picture has to be decoded.
        var first: Duration = .seconds(10)
        /// How long the next picture has after any other.
        var later: Duration = .seconds(5)
    }

    private let timing: Timing
    private let ask: @Sendable (MediaMessage) -> Void
    /// What the stream of packets last said.
    private var newest: UInt32?
    private var streamNeedsKeyframe = false
    private var passedAny = false
    private var waiting: (number: UInt32, since: Instant, asked: Bool)?
    /// The last new piece of the newest possible keyframe.
    private var assembling: Instant?
    private var firstVideo: Instant?
    private var asked: Instant?
    /// Packets of video since a keyframe was last asked for.
    private var packetsSinceAsked = 0
    /// The newest picture at which decoding has stopped, until it goes on.
    private var halted: UInt32?
    /// When a picture was last decoded, or when the desktop began.
    private var progress: Instant
    private var decoded = 0

    /// `ask` sends the Mac a message.
    init(timing: Timing = Timing(), at start: Instant, ask: @escaping @Sendable (MediaMessage) -> Void) {
        self.timing = timing
        self.ask = ask
        progress = start
    }

    /// The desktop begins now.
    func begin(at now: Instant) {
        progress = now
    }

    /// A packet of video came. `newest` is the newest picture that any
    /// packet so far was part of, `needsKeyframe` whether the packets that
    /// have come can make no picture until a keyframe, and `passedAny`
    /// whether they have made a whole picture yet. `waitingFor` names a
    /// missing picture that can still be repaired.
    func videoCame(newest: UInt32?, needsKeyframe: Bool, passedAny: Bool, waitingFor: UInt32? = nil,
                   update: PictureStream.Update = .other, at now: Instant) {
        switch update {
        case .ignored: return
        case .older: break
        case .assemblingKeyframe: assembling = now
        case .other: assembling = nil
        }
        if firstVideo == nil { firstVideo = now }
        packetsSinceAsked += 1
        self.newest = newest
        streamNeedsKeyframe = needsKeyframe
        self.passedAny = passedAny
        if waitingFor != waiting?.number {
            waiting = waitingFor.map { ($0, now, false) }
        }
        if needsKeyframe { askForKeyframe(at: now) }
    }

    /// Decoding stopped at the picture `number`, and goes on only from a
    /// keyframe newer than that.
    func decodingHalted(at number: UInt32, now: Instant) {
        halted = Self.later(halted, number)
        askForKeyframe(at: now)
    }

    /// Looks at how the pictures are doing, which is to be done several
    /// times a second. `decoded` is how many have been decoded so far, and
    /// `awaitsKeyframe` whether decoding still waits for a keyframe after
    /// it stopped. Returns false once the desktop should end.
    func check(decoded: Int, awaitsKeyframe: Bool, at now: Instant) -> Bool {
        if decoded != self.decoded {
            self.decoded = decoded
            progress = now
        }
        let quiet = progress.duration(to: now)
        guard quiet < (decoded == 0 ? timing.first : timing.later) else { return false }
        if !awaitsKeyframe { halted = nil }
        // Ask once for a gap even when there aren't enough later
        // pictures to prove the loss. A late repair cancels this wait.
        if let waiting, !waiting.asked, waiting.since.duration(to: now) >= timing.reorder {
            askForKeyframe(at: now)
        }
        // Pictures keep coming that nothing can be made of.
        if streamNeedsKeyframe || halted != nil, packetsSinceAsked > 0 { askForKeyframe(at: now) }
        // The keyframe sent in answer may have been lost whole, so that
        // nothing arrives to say so.
        if quiet >= timing.stall, asked.map({ $0.duration(to: now) >= timing.stall }) ?? true {
            askForKeyframe(at: now, stalled: true)
        }
        return true
    }

    private func askForKeyframe(at now: Instant, stalled: Bool = false) {
        // The first keyframe may still be arriving.
        if !passedAny, let firstVideo, firstVideo.duration(to: now) < timing.startup { return }
        if let asked, asked.duration(to: now) < timing.interval { return }
        // A large keyframe may still be coming in over a slow path.
        // Only new pieces buy it time, never beyond the stall check.
        if !stalled, let assembling, assembling.duration(to: now) < timing.reorder { return }
        asked = now
        waiting?.asked = true
        packetsSinceAsked = 0
        // The Mac may have sent a keyframe up to where decoding stopped,
        // which came whole and is no answer.
        ask(.keyframeRequest(newest: Self.later(newest, halted.map { $0 &+ 1 })))
    }

    /// The later of two pictures' numbers, which wrap.
    private static func later(_ one: UInt32?, _ other: UInt32?) -> UInt32? {
        guard let one, let other else { return one ?? other }
        return other.isNewer(than: one) ? other : one
    }
}
