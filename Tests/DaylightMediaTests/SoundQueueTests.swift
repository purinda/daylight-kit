import DaylightWire
import Foundation
import Testing
@testable import DaylightMedia

/// A Mac, a path and an output for a ``SoundQueue``, in made-up time. Each
/// Opus packet is its number, so that what is played can be told apart.
private struct SyntheticSoundPath {
    /// What an output heard.
    struct Heard {
        var packets: [Int] = []
        var gaps = 0
        /// Packets that the queue says a gap was played for, from the start.
        var concealed: UInt32 = 0
        /// Frames that a read asked for and didn't get, once playing began.
        var short = 0
        /// The most and the least there was after a read, in frames.
        var most = 0
        var least = Int.max
    }

    /// How long a packet takes to come, in microseconds. Nil if it is lost.
    var delay: (_ packet: Int, _ isRepair: Bool, _ time: Int) -> Int? = { _, _, _ in 20_000 }
    /// Frames the output takes at a time.
    var reads = 512
    /// How much faster than the Mac's the output's clock is, in millionths.
    var drift = 0.0

    /// Runs for `seconds`, and tells what was heard after `skipped` of them.
    func run(seconds: Double, skipping skipped: Double = 0, firstSequence: UInt16 = 0) throws -> Heard {
        var arrivals: [(time: Int, order: Int, bytes: Data)] = []
        for number in 0..<Int(seconds * 200) {
            let time = number * 5000
            if let delay = delay(number, false, time) {
                arrivals.append((time + delay, arrivals.count, Self.sound(number, firstSequence)))
            }
            guard number % 4 == 3 else { continue }
            for index in 0..<2 {
                guard let delay = delay(number + index, true, time) else { continue }
                arrivals.append((time + delay, arrivals.count, Self.repair(index, after: number, firstSequence)))
            }
        }
        arrivals.sort { ($0.time, $0.order) < ($1.time, $1.order) }

        var (queue, heard, buffered, hasBegun) = (SoundQueue(), Heard(), 0, false)
        let epoch = ContinuousClock.now
        let readTime = Double(reads) / 48_000 * 1_000_000 / (1 + drift / 1_000_000)
        // The output reads at a time of its own, and the looks are now and
        // then a millisecond late.
        var (nextRead, nextLook, readsDone, looks, arrived) = (1234.0, 700, 0, 0, 0)
        let end = Int(seconds * 1_000_000)
        while true {
            let arrival = arrived < arrivals.count ? arrivals[arrived].time : .max
            let time = min(arrival, Int(nextRead), nextLook)
            guard time < end else { break }
            let isHeard = Double(time) >= skipped * 1_000_000
            if Int(nextRead) == time {
                if hasBegun, isHeard {
                    heard.short += max(reads - buffered, 0)
                    heard.most = max(heard.most, buffered)
                    heard.least = min(heard.least, buffered - reads)
                }
                buffered = max(buffered - reads, 0)
                readsDone += 1
                nextRead = 1234 + Double(readsDone) * readTime
                continue
            }
            if arrival == time {
                try queue.receive(arrivals[arrived].bytes, at: epoch + .microseconds(time))
                arrived += 1
            } else {
                looks += 1
                nextLook = 700 + looks * 5000 + (looks % 7 == 0 ? 900 : 0)
            }
            for step in queue.next(buffered: buffered, reads: reads, at: epoch + .microseconds(time)) {
                hasBegun = true
                buffered += SoundFormat.packetFrames
                guard isHeard else { continue }
                switch step {
                case .packet(let opus): heard.packets.append(opus.reduce(0) { $0 << 8 | Int($1) })
                case .gap: heard.gaps += 1
                }
            }
        }
        heard.concealed = queue.concealed
        return heard
    }

    private static func payload(_ number: Int) -> Data {
        let opus = Data([UInt8(number >> 16 & 0xFF), UInt8(number >> 8 & 0xFF), UInt8(number & 0xFF)])
        return opus + Data(repeating: 125, count: 125)
    }

    private static func header(_ kind: UInt8, _ sequence: UInt16) -> Data {
        Data([0x80, kind, UInt8(sequence >> 8), UInt8(sequence & 0xFF)]) + Data(count: 8)
    }

    private static func sound(_ number: Int, _ first: UInt16) -> Data {
        header(0x61, first &+ UInt16(truncatingIfNeeded: number)) + payload(number)
    }

    /// Worked out a byte at a time from the documented sum.
    private static func repair(_ index: Int, after number: Int, _ first: UInt16) -> Data {
        let weights: [[UInt8]] = [[0x77, 0x40, 0x38, 0x0E], [0xC7, 0xA7, 0x0D, 0x6C]]
        let block = first &+ UInt16(truncatingIfNeeded: number - 3)
        let payloads = (0..<4).map { Array(payload(number - 3 + $0)) }
        // After the Opus bytes there is only padding, which is all alike.
        var sum = (0..<4).map { byte in
            (0..<4).reduce(UInt8(0)) { $0 ^ SyntheticParity.product(payloads[$1][byte], weights[index][$1]) }
        }
        sum += [UInt8](repeating: sum[3], count: 124)
        return header(0x7F, block &+ 4 &+ UInt16(index))
            + Data([UInt8(index), 0x61, UInt8(block >> 8), UInt8(block & 0xFF)]) + Data(count: 8) + Data(sum)
    }
}

private func isInOrder(_ packets: [Int]) -> Bool {
    zip(packets, packets.dropFirst()).allSatisfy { $0 < $1 }
}

@Suite(.timeLimit(.minutes(1))) struct SoundQueueTests {
    /// Nothing is added, passed over or missed while the path is steady,
    /// however much the output takes at a time and wherever it begins.
    @Test(arguments: [64, 256, 512, 940, 1024, 2048, 4096], [17_000, 20_300, 23_900])
    func leavesSteadySoundAlone(reads: Int, delay: Int) throws {
        let heard = try SyntheticSoundPath(delay: { _, _, _ in delay }, reads: reads).run(seconds: 12)
        #expect(heard.gaps == 0 && heard.short == 0)
        #expect(heard.packets.count > 2300 && heard.packets == Array(heard.packets[0]..<heard.packets[0] + heard.packets.count))
        // It is heard no later than it must be.
        #expect(heard.most <= SoundQueue.Levels(reads: reads).most + reads + 240)
    }

    /// The delay that an iPhone's usual reads give, in milliseconds.
    @Test(arguments: [(256, 45), (512, 60), (1024, 90)]) func keepsSoundPrompt(reads: Int, milliseconds: Int) throws {
        let heard = try SyntheticSoundPath(reads: reads).run(seconds: 5)
        #expect(heard.most <= milliseconds * 48)
    }

    /// Two of every six packets can be lost without a gap, and sequences
    /// wrap on the way.
    @Test(arguments: [[0, 1], [1, 2], [2, 3], [0, 3], [3, 4], [4, 5]], [128, 256, 512, 1024])
    func hearsNoLossThatRepairCovers(_ lost: [Int], reads: Int) throws {
        let path = SyntheticSoundPath(delay: { number, isRepair, _ in
            // Repair goes by the numbers of the packets it borrows from.
            let place = isRepair ? 4 + (number + 1) % 4 : number % 4
            return lost.contains(place) ? nil : 20_000
        }, reads: reads)
        let heard = try path.run(seconds: 8, skipping: 3, firstSequence: 0xFC00)
        #expect(heard.gaps == 0 && heard.short == 0 && heard.packets.count > 980)
        #expect(heard.packets == Array(heard.packets[0]..<heard.packets[0] + heard.packets.count))
    }

    /// A gap takes the place of each packet that is lost for good, and the
    /// rest are heard. Waiting for them took what is kept in hand, so there
    /// may be one more gap to make up for that.
    @Test func playsAGapForEachPacketLostForGood() throws {
        let path = SyntheticSoundPath(delay: { number, _, _ in (1000..<1004).contains(number) ? nil : 20_000 })
        let heard = try path.run(seconds: 10)
        #expect(heard.concealed == 4 && heard.gaps <= 5 && heard.short == 0 && isInOrder(heard.packets))
        #expect(!heard.packets.contains { (1000..<1004).contains($0) } && heard.packets.contains(1004))
    }

    /// Packets that take up to 40 ms longer than others, out of order. It
    /// learns to wait for them.
    @Test(arguments: [10_000, 25_000, 40_000]) func learnsToWaitForAnUnsteadyPath(_ jitter: Int) throws {
        var random = SeededGenerator(UInt64(jitter))
        let delays = (0..<20_000).map { _ in 15_000 + Int.random(in: 0...jitter, using: &random) }
        let path = SyntheticSoundPath(delay: { number, isRepair, _ in delays[(number * 2 + (isRepair ? 1 : 0)) % delays.count] })
        let heard = try path.run(seconds: 40, skipping: 15)
        #expect(isInOrder(heard.packets) && heard.packets.count > 4950)
        #expect(heard.gaps <= 10 && heard.short == 0)
    }

    /// A path that says nothing for 90 ms every other second, as Wi-Fi does
    /// when a phone looks for other networks, and then says it all at once.
    @Test func learnsToBridgePauses() throws {
        let path = SyntheticSoundPath(delay: { _, _, time in
            let into = (time + 20_000) % 2_000_000
            return into < 90_000 && time > 1_000_000 ? 20_000 + 90_000 - into : 20_000
        })
        let heard = try path.run(seconds: 50, skipping: 15)
        // It may still find that it needs a packet more.
        #expect(heard.gaps <= 2 && heard.short == 0 && isInOrder(heard.packets))
        #expect(heard.most < 48 * 150)
    }

    /// Two clocks that differ by more than any real ones do.
    @Test(arguments: [-300.0, 300]) func makesUpForClocksThatDiffer(_ drift: Double) throws {
        let heard = try SyntheticSoundPath(drift: drift).run(seconds: 120, skipping: 5)
        #expect(heard.short == 0 && isInOrder(heard.packets))
        // 36 ms in two minutes is seven packets, and little more.
        let passedOver = heard.packets.last! - heard.packets[0] + 1 - heard.packets.count
        #expect(heard.gaps + passedOver <= 10 && (drift > 0 ? passedOver : heard.gaps) == 0)
        #expect(heard.most <= SoundQueue.Levels(reads: 512).most + 512 + 5 * 240)
    }

    /// Silence, and then the sound of now rather than of then.
    @Test func beginsAgainWithTheNewestAfterASilence() throws {
        let path = SyntheticSoundPath(delay: { _, _, time in
            (2_000_000..<2_800_000).contains(time) ? 2_800_000 - time + 20_000 : 20_000
        })
        let heard = try path.run(seconds: 6)
        #expect(heard.gaps >= SoundQueue.mostGaps && isInOrder(heard.packets))
        // The packets of the silence are passed over but for the last few.
        #expect(heard.packets.filter { (404..<540).contains($0) }.isEmpty)
        // A little more is kept for a while, in case the path pauses again.
        let after = try path.run(seconds: 6, skipping: 3.5)
        #expect(after.gaps == 0 && after.short == 0 && after.most < 48 * 120)
        #expect(try path.run(seconds: 30, skipping: 20).most <= SoundQueue.Levels(reads: 512).most + 512 + 240)
    }

    @Test func beginsAgainFromAPacketFarAhead() throws {
        let path = SyntheticSoundPath(delay: { number, _, _ in (400..<700).contains(number) ? nil : 20_000 })
        let heard = try path.run(seconds: 6)
        #expect(isInOrder(heard.packets) && heard.packets.last! > 1150)
    }

    /// The path's delay falls by 80 ms, and what is kept goes back to what
    /// is needed.
    @Test func givesUpWhatIsNoLongerNeeded() throws {
        let path = SyntheticSoundPath(delay: { _, _, time in time < 5_000_000 ? 100_000 : 20_000 })
        let heard = try path.run(seconds: 40, skipping: 25)
        #expect(heard.gaps == 0 && heard.short == 0)
        #expect(heard.most <= SoundQueue.Levels(reads: 512).most + 512 + 240)
    }

    @Test func refusesWhatIsNotSoundAndGoesOn() throws {
        var queue = SoundQueue()
        #expect(throws: WireError.self) { try queue.receive(Data(count: 140), at: .now) }
        #expect(queue.next(buffered: 0, reads: 512, at: .now).isEmpty)
        #expect(queue.concealed == 0)
    }
}
