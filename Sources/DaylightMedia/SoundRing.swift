import Foundation
import os

/// Sound on its way from the queue that decodes it to the thread that plays
/// it, which must never wait.
///
/// One thread writes and one reads. They share only two counts, behind a
/// lock that neither holds for longer than it takes to read or add to them.
/// The samples themselves are copied outside it, since a frame belongs to
/// the writer until it is counted as written, and to the reader until it is
/// counted as read.
final class SoundRing: @unchecked Sendable {
    /// More frames than are ever kept waiting: see
    /// ``SoundQueue/mostBuffered``.
    static let capacity = 24_576
    /// Frames over which sound that stops or begins fades, 2.5 ms, so that
    /// it doesn't click.
    static let fade = 120

    private struct Counts {
        var written = 0
        var read = 0
        var longestRead = 0
    }

    private let samples = UnsafeMutableBufferPointer<Float>.allocate(capacity: capacity * SoundFormat.channels)
    private let counts = OSAllocatedUnfairLock(initialState: Counts())
    /// Whether the last read ran short. It belongs to the reader.
    private var wasSilent = true

    init() { samples.initialize(repeating: 0) }

    deinit { samples.deallocate() }

    /// The frames still to be read, and the most that a read has asked for.
    var state: (buffered: Int, reads: Int) {
        counts.withLock { ($0.written - $0.read, $0.longestRead) }
    }

    /// Adds frames, left and right in turn. Returns false, having added
    /// none, if they don't fit.
    @discardableResult
    func write(_ frames: UnsafeBufferPointer<Float>) -> Bool {
        let count = frames.count / SoundFormat.channels
        let (written, isRoom) = counts.withLock { ($0.written, $0.written - $0.read + count <= Self.capacity) }
        guard isRoom else { return false }
        for index in 0..<count * SoundFormat.channels {
            samples[(written * SoundFormat.channels + index) % samples.count] = frames[index]
        }
        counts.withLock { $0.written += count }
        return true
    }

    /// Fills `frames` with the next ones. Silence takes the place of any
    /// that aren't there, and the sound fades into it and out of it again.
    func read(into frames: UnsafeMutableBufferPointer<Float>) {
        let wanted = frames.count / SoundFormat.channels
        let (first, there) = counts.withLock { counts in
            counts.longestRead = max(counts.longestRead, wanted)
            return (counts.read, min(counts.written - counts.read, wanted))
        }
        for index in 0..<there * SoundFormat.channels {
            frames[index] = samples[(first * SoundFormat.channels + index) % samples.count]
        }
        for index in there * SoundFormat.channels..<frames.count { frames[index] = 0 }
        counts.withLock { $0.read += there }

        if there > 0, wasSilent {
            scale(frames, from: 0, count: min(Self.fade, there)) { Float($0) / Float($1) }
        }
        if there < wanted, there > 0 {
            let count = min(Self.fade, there)
            scale(frames, from: there - count, count: count) { Float($1 - $0) / Float($1) }
        }
        wasSilent = there < wanted
    }

    /// Empties it, for an output that begins afresh. Only while nothing
    /// reads or writes.
    func clear() {
        counts.withLock { $0 = Counts() }
        wasSilent = true
    }

    private func scale(_ frames: UnsafeMutableBufferPointer<Float>, from first: Int, count: Int,
                       by level: (Int, Int) -> Float) {
        for frame in 0..<count {
            for channel in 0..<SoundFormat.channels {
                frames[(first + frame) * SoundFormat.channels + channel] *= level(frame, count)
            }
        }
    }
}
