import DaylightWire
import Foundation

/// Decides what to play of a Mac's sound, and when to stop waiting for a
/// packet that hasn't come.
///
/// Packets are put in order, and lost ones rebuilt as soon as their block
/// allows. Everything up to the first that is missing goes to the output at
/// once. The missing one is waited for until the output is about to run
/// short, and then a gap is played for it.
///
/// How much sound is kept waiting to be played, which is how late it is
/// heard, starts at what the output's reads need. What matters after that is
/// the least there was at any time. Twice a second, too little adds gaps: as
/// many as the latest packet was late, or one. Only after ten seconds in
/// which there was always too much is any passed over, so that a path that
/// pauses now and then keeps what it needs. The Mac's clock and this
/// device's may differ, and this makes up for that too.
///
/// When nothing comes at all, playing stops after a few gaps, and begins
/// again once there is enough. One queue uses it.
struct SoundQueue {
    enum Step: Equatable {
        /// Play this Opus packet.
        case packet(Data)
        /// Play a packet's worth of sound made up from what came before.
        case gap
    }

    /// Amounts of sound in frames, for an output that takes `reads` frames
    /// at a time.
    struct Levels: Equatable {
        /// The largest read there is room for, about 85 ms.
        static let longestRead = 4096
        /// The longest between two calls of ``next(buffered:reads:at:)``.
        /// They are 5 ms apart, and may be a little late.
        private static let betweenLooks = 288
        /// How long the first packet of a block waits for its repair, which
        /// follows the fourth.
        private static let repairWait = 3 * SoundFormat.packetFrames

        /// With less than this the output may run short before the next look.
        let low: Int
        /// The least to have at any time.
        let least: Int
        /// The most to have at every time.
        let most: Int
        /// The packets to have before playing begins.
        let beginning: Int
        /// With this much, none is added.
        let enough: Int

        init(reads: Int) {
            let packet = SoundFormat.packetFrames, reads = min(max(reads, 1), Self.longestRead)
            low = Self.taken(in: Self.betweenLooks, by: reads) + 48
            // Time for repair, or for packets that come out of turn. Reads
            // so long that one seldom falls in it needn't be allowed for.
            least = low + min(Self.taken(in: Self.repairWait, by: reads), 1024)
            // Playing begins somewhere between two reads and between two
            // packets, so the least there is afterwards settles up to one of
            // each below this, or up to a packet above it. Neither is out of
            // bounds, so that steady sound is never changed.
            beginning = (least + reads + 2 * packet - 1) / packet
            most = (beginning + 1) * packet
            enough = (beginning + SoundQueue.mostExtra) * packet
        }

        /// The most that reads can take in the time that `frames` play for.
        private static func taken(in frames: Int, by reads: Int) -> Int {
            (frames + reads - 1) / reads * reads
        }
    }

    /// Gaps in a row before playing stops.
    static let mostGaps = 4
    /// A packet with none after it is late once nothing has come for this
    /// long. With one after it, it is out of order or lost.
    static let lateAfter: Duration = .milliseconds(10)
    /// How long to let a burst that follows a silence finish, so that what
    /// is stale in it is passed over.
    static let settling: Duration = .milliseconds(2)
    /// How often there may turn out to have been too little.
    static let interval: Duration = .milliseconds(500)
    /// How long there must have been too much before any is passed over.
    static let calm: Duration = .seconds(10)
    /// The most packets added because the path needs them, 120 ms.
    static let mostExtra = 24
    /// Packets above the most there should be that are passed over at once.
    /// Fewer go one at a time, which is harder to hear.
    static let farAbove = 8
    /// Packets ahead of the next, 320 ms, beyond which playing begins again.
    static let furthest = 64
    /// The output is never given more than this many frames.
    static let mostBuffered = furthest * SoundFormat.packetFrames

    /// How many packets were lost for good, or came too late.
    private(set) var concealed: UInt32 = 0

    /// Opus packets that have come and not been played, by sequence.
    private var held: [UInt16: Data] = [:]
    /// The blocks that aren't played through, by their first sequence.
    private var blocks: [UInt16: SoundBlock] = [:]
    /// The packets that a gap was played for lately.
    private var missed: Set<UInt16> = []
    /// The next packet to play. Nil until one has come.
    private var next: UInt16?
    private var lastArrival: ContinuousClock.Instant?

    private var isPlaying = false
    private var hasPlayed = false
    /// When there was first enough to begin again.
    private var ready: ContinuousClock.Instant?
    private var gapsInARow = 0
    /// Gaps to play so as to have more.
    private var gapsToAdd = 0
    /// The size of the output's reads that playing began with.
    private var reads = 0

    /// The least there was at any time since `start`.
    private struct Least {
        let start: ContinuousClock.Instant
        var frames = Int.max
    }

    /// Packets added lately, which are wanted again if playing stops.
    private var extra = 0
    /// How many packets too late the latest of the late ones came.
    private var lateness = 0
    /// Since the last time any might have been added, and since the last
    /// time any was added or passed over.
    private var lately: Least?
    private var throughout: Least?

    /// Takes a packet from the sound channel. Fails, having changed nothing,
    /// for one that no Mac sends.
    mutating func receive(_ packet: Data, at now: ContinuousClock.Instant) throws(WireError) {
        switch try SoundPacket(packet) {
        case .sound(let sequence, let payload):
            lastArrival = now
            if next == nil { next = sequence }
            if isWanted(sequence) { keep(payload, sequence) }
            // One that came too late can still help to rebuild the others.
            let (block, index) = Self.place(of: sequence)
            guard ahead(block &+ 3) >= 0 else { return }
            for rebuilt in blocks[block, default: SoundBlock()].insert(payload, at: index) {
                keep(rebuilt.payload, block &+ UInt16(rebuilt.index))
            }
        case .repair(let index, let block, let bytes):
            lastArrival = now
            // Nothing is known of what comes before the first packet.
            guard next != nil, ahead(block &+ 3) >= 0, ahead(block) < Self.furthest else { return }
            for rebuilt in blocks[block, default: SoundBlock()].insertRepair(bytes, at: index) {
                keep(rebuilt.payload, block &+ UInt16(rebuilt.index))
            }
        }
    }

    /// What to give the output now, which has `buffered` frames still to
    /// play and takes `reads` at a time. Ask at least every 5 ms.
    mutating func next(buffered: Int, reads: Int, at now: ContinuousClock.Instant) -> [Step] {
        guard next != nil, reads > 0 else { return [] }
        // Reads that need more than there ever was would each run short.
        if isPlaying, reads > self.reads { stop() }
        if isPlaying {
            adjust(buffered: buffered, reads: reads, at: now)
        } else {
            guard begin(reads: reads, at: now) else { return [] }
        }

        let low = Levels(reads: reads).low
        var steps = [Step](repeating: .gap, count: gapsToAdd)
        var buffered = buffered + gapsToAdd * SoundFormat.packetFrames
        gapsToAdd = 0
        while buffered < Self.mostBuffered, let next {
            if let packet = held.removeValue(forKey: next) {
                steps.append(.packet(packet))
                gapsInARow = 0
            } else {
                guard buffered < low, isLate(at: now) else { break }
                guard gapsInARow < Self.mostGaps else {
                    stop()
                    break
                }
                steps.append(.gap)
                gapsInARow += 1
                concealed &+= 1
                missed.insert(next)
            }
            advance()
            buffered += SoundFormat.packetFrames
        }
        return steps
    }

    // MARK: Packets

    private static func place(of sequence: UInt16) -> (block: UInt16, index: Int) {
        let index = sequence % UInt16(SoundBlock.packets)
        return (sequence &- index, Int(index))
    }

    /// How many packets after the next one this is.
    private func ahead(_ sequence: UInt16) -> Int {
        next.map { Int(Int16(bitPattern: sequence &- $0)) } ?? 0
    }

    /// Whether a packet can still be played. Notes how late one is that
    /// would have been, and begins again from one that is far ahead.
    private mutating func isWanted(_ sequence: UInt16) -> Bool {
        let ahead = ahead(sequence)
        if ahead < 0 {
            if missed.remove(sequence) != nil { lateness = max(lateness, -ahead) }
            return false
        }
        if ahead >= Self.furthest {
            held.removeAll()
            blocks.removeAll()
            missed.removeAll()
            next = sequence
            stop()
        }
        return true
    }

    private mutating func keep(_ payload: Data, _ sequence: UInt16) {
        guard ahead(sequence) >= 0, held[sequence] == nil, let opus = SoundPacket.opus(in: payload) else { return }
        held[sequence] = opus
    }

    private mutating func advance() {
        guard let played = next else { return }
        let following = played &+ 1
        next = following
        if following % UInt16(SoundBlock.packets) == 0 { blocks[played &- 3] = nil }
        missed.remove(played &- UInt16(Self.furthest))
    }

    private mutating func passOver(_ count: Int) {
        for _ in 0..<count {
            if let next { held[next] = nil }
            advance()
        }
    }

    private func isLate(at now: ContinuousClock.Instant) -> Bool {
        !held.isEmpty || lastArrival.map { now - $0 >= Self.lateAfter } ?? true
    }

    // MARK: How much to keep

    private mutating func stop() {
        isPlaying = false
        ready = nil
    }

    /// Begins with the newest packets, once there are enough.
    private mutating func begin(reads: Int, at now: ContinuousClock.Instant) -> Bool {
        extra = min(extra + lateness, Self.mostExtra)
        lateness = 0
        let wanted = Levels(reads: reads).beginning + extra
        let places = held.keys.map(ahead)
        guard let first = places.min(), let last = places.max(), last - first + 1 >= wanted else {
            ready = nil
            return false
        }
        if hasPlayed {
            let since = ready ?? now
            ready = since
            guard now - since >= Self.settling else { return false }
        }
        passOver(max(first, last - wanted + 1))
        ready = nil
        isPlaying = true
        hasPlayed = true
        self.reads = reads
        gapsInARow = 0
        gapsToAdd = 0
        lately = Least(start: now)
        throughout = Least(start: now)
        return true
    }

    /// Keeps what waits to be played within bounds.
    private mutating func adjust(buffered: Int, reads: Int, at now: ContinuousClock.Instant) {
        guard var lately, var throughout else { return }
        defer { (self.lately, self.throughout) = (lately, throughout) }
        // Up to the last that has come. What is missing before it will be
        // there, or a gap will.
        let waiting = held.keys.map(ahead).max().map { $0 + 1 } ?? 0
        let there = buffered + waiting * SoundFormat.packetFrames
        lately.frames = min(lately.frames, there)
        throughout.frames = min(throughout.frames, there)
        guard now - lately.start >= Self.interval else { return }

        let levels = Levels(reads: reads)
        let short = lateness > 0 ? lateness : lately.frames < levels.least ? 1 : 0
        lateness = 0
        lately = Least(start: now)
        if short > 0, there < levels.enough {
            gapsToAdd = min(short, Self.mostExtra)
            extra = min(extra + gapsToAdd, Self.mostExtra)
            throughout = Least(start: now)
        } else if now - throughout.start >= Self.calm {
            let above = (throughout.frames - levels.most + SoundFormat.packetFrames - 1) / SoundFormat.packetFrames
            if above > 0 { passOver(above > Self.farAbove ? above : 1) }
            extra = max(extra - 1, 0)
            throughout = Least(start: now)
        }
    }
}
