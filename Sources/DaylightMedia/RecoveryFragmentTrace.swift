#if DAYLIGHT_SESSION_DIAGNOSTICS
import DaylightDirect
import Foundation
import os

/// Observe decisions already taken by PictureStream. No packet bytes survive
/// the call. A missing first fragment can hide the type, so consumers must
/// join these candidates with the sender's keyframe IDs before counting them.
final class RecoveryFragmentTrace: MediaDiagnostics.RecoveryTrace {
    static func make(environment: [String: String]) -> RecoveryFragmentTrace? {
        #if os(macOS) || targetEnvironment(simulator)
        if environment["DAYLIGHT_BENCHMARK"] == "1", environment["DAYLIGHT_BENCHMARK_CLIENT_TRACE"] == "1" {
            return RecoveryFragmentTrace()
        }
        #endif
        return nil
    }

    enum Admission { case accepted, late, rejected }

    private struct Block {
        let required: Int
        var seen = Set<Int>()
        var admitted = Set<Int>()
    }

    private struct Entry {
        var counts: MediaDiagnostics.RecoveryPicture
        let first: ContinuousClock.Instant
        var last: ContinuousClock.Instant
        var blocks = [Int: Block]()

        mutating func add(_ packet: VideoPacket, _ admission: Admission) {
            let block = packet.block
            if blocks[block] == nil {
                blocks[block] = Block(required: packet.shape.data)
                counts.required += packet.shape.data
                counts.seenBlocks += 1
            }
            if !blocks[block]!.seen.insert(packet.index).inserted {
                counts.duplicate += 1
            } else if packet.index < packet.shape.data {
                counts.data += 1
            } else {
                counts.parity += 1
            }

            switch admission {
            case .accepted:
                blocks[block]!.admitted.insert(packet.index)
            case .late:
                // Trailing parity after successful assembly is normal.
                if !counts.assembled { counts.late += 1 }
            case .rejected:
                counts.rejected += 1
                // PictureStream abandons the entire partial on an error.
                for key in Array(blocks.keys) { blocks[key]!.admitted.removeAll() }
            }
        }

        func summary(at now: ContinuousClock.Instant) -> MediaDiagnostics.RecoveryPicture {
            var result = counts
            result.firstAgeMs = max(0, Int((first.duration(to: now) / .milliseconds(1)).rounded()))
            result.lastAgeMs = max(0, Int((last.duration(to: now) / .milliseconds(1)).rounded()))
            // Surplus parity in one block cannot rescue a different block.
            // Add host data count minus required for blocks never observed.
            result.shortfall = blocks.values.reduce(0) { $0 + max(0, $1.required - $1.admitted.count) }
            return result
        }
    }

    private static let limit = 64
    private struct State {
        var entries = [UInt32: Entry]()
        var deltas = [UInt32?](repeating: nil, count: limit)
        var truncated = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func observe(_ packet: VideoPacket, _ admission: Admission, assembledKeyframe: Bool? = nil,
                 at now: ContinuousClock.Instant = .now) {
        let id = packet.picture
        let slot = Int(id) % Self.limit
        state.withLock { state in
            if state.deltas[slot] == id { return }
            // Only data packet zero of block zero has the picture header.
            // FEC may recover it later, in which case use the assembly result.
            let isDelta = packet.block == 0 && packet.index == 0
                && packet.bytes.count >= VideoPacket.headerSize + ArrivingPicture.headerSize
                && packet.bytes[packet.bytes.startIndex + VideoPacket.headerSize + 3] == 1
            if assembledKeyframe == false || isDelta {
                state.entries[id] = nil
                state.deltas[slot] = id
                return
            }
            if state.entries[id] == nil {
                guard state.entries.count < Self.limit else { state.truncated = true; return }
                let counts = MediaDiagnostics.RecoveryPicture(picture: id, blocks: packet.blocks)
                state.entries[id] = Entry(counts: counts, first: now, last: now)
            }
            state.entries[id]!.last = now
            state.entries[id]!.add(packet, admission)
            if assembledKeyframe == true { state.entries[id]!.counts.assembled = true }
        }
    }

    func summary(at now: ContinuousClock.Instant) -> (pictures: [MediaDiagnostics.RecoveryPicture], truncated: Bool) {
        state.withLock { state in
            let pictures = state.entries.values.sorted { $0.first < $1.first }.map { $0.summary(at: now) }
            return (pictures, state.truncated)
        }
    }
}
#endif
