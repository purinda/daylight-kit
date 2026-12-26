import Foundation
import os

/// Several local decisions and remote messages share the same wire reason.
enum SessionEndOrigin: String, Codable, Sendable {
    case clientStop, clientRelease, host, controlClosed, controlTimeout, controlBacklog, protocolError, media
}

package enum MediaEndCause: String, Codable, Sendable {
    case datagramClosed, unreadableDatagrams, displayTimeout, firstPictureTimeout, pictureStall
}

#if DAYLIGHT_SESSION_DIAGNOSTICS
package protocol DiagnosedMedia: Sendable {
    var diagnostics: MediaDiagnostics { get }
}

/// Crosses from the receiver queue to the control queue at teardown. No
/// sampling timer of its own and no lock on the packet or decoder hot path.
package final class MediaDiagnostics: Sendable {
    private struct Sample {
        var decoded = 0
        var lastDecode: ContinuousClock.Instant?
        var lastVideo: ContinuousClock.Instant?
        var awaitingKeyframe = false
        var failure: MediaEndCause?
        var firstReport: ContinuousClock.Instant?
        var recent: [(bucket: Int, time: ContinuousClock.Instant, report: Report)] = []
    }

    /// Cumulative counts from the last report of each half second. Preserve
    /// transient queue spikes and keyframe waits between those reports.
    struct Report: Codable, Sendable, Equatable {
        var ageMs = 0
        let newest: UInt32
        let datagrams: UInt32
        let skipped: UInt32
        let decoded: Int
        let refused: Int
        let discarded: Int
        let overflows: Int
        let peakQueueMs: Int
        let awaitedKeyframe: Bool
    }

    struct Summary: Codable, Sendable, Equatable {
        let decoded: Int
        let decodeAgeMs: Int?
        let videoAgeMs: Int?
        let awaitingKeyframe: Bool
        let failure: MediaEndCause?
        let recent: [Report]?
    }

    package var failure: MediaEndCause? { sample.withLock(\.failure) }

    private let sample = OSAllocatedUnfairLock(initialState: Sample())

    package init() {}

    package func update(decoded: Int, awaitingKeyframe: Bool, lastVideo: ContinuousClock.Instant?,
                        at now: ContinuousClock.Instant) {
        sample.withLock {
            if decoded != $0.decoded { $0.lastDecode = now }
            $0.decoded = decoded
            $0.lastVideo = lastVideo
            $0.awaitingKeyframe = awaitingKeyframe
        }
    }

    package func report(newest: UInt32, datagrams: UInt32, queueMs: Int, skipped: UInt32,
                        refused: Int, discarded: Int, overflows: Int, at now: ContinuousClock.Instant) {
        sample.withLock { state in
            let first = state.firstReport ?? now
            state.firstReport = first
            let bucket = milliseconds(first.duration(to: now)) / 500
            let previous = state.recent.last?.bucket == bucket ? state.recent.popLast()?.report : nil
            let report = Report(newest: newest, datagrams: datagrams, skipped: skipped, decoded: state.decoded,
                                refused: refused, discarded: discarded, overflows: overflows,
                                peakQueueMs: max(queueMs, previous?.peakQueueMs ?? 0),
                                awaitedKeyframe: state.awaitingKeyframe || previous?.awaitedKeyframe == true)
            // The current bucket and six seconds of history, even if the receiver paused.
            state.recent.removeAll { $0.bucket < bucket - 12 }
            state.recent.append((bucket, now, report))
        }
    }

    package func failed(_ cause: MediaEndCause) {
        sample.withLock { if $0.failure == nil { $0.failure = cause } }
    }

    func summary(at now: ContinuousClock.Instant) -> Summary {
        sample.withLock { state in
            Summary(decoded: state.decoded,
                    decodeAgeMs: state.lastDecode.map { milliseconds($0.duration(to: now)) },
                    videoAgeMs: state.lastVideo.map { milliseconds($0.duration(to: now)) },
                    awaitingKeyframe: state.awaitingKeyframe, failure: state.failure,
                    recent: state.recent.map { entry in
                        var report = entry.report
                        report.ageMs = milliseconds(entry.time.duration(to: now))
                        return report
                    })
        }
    }
}

func milliseconds(_ duration: Duration) -> Int {
    max(0, Int((duration / .milliseconds(1)).rounded()))
}

struct SessionDiagnosticEvent: Codable, Sendable, Equatable {
    let endedAt: Date
    let durationMs: Int
    let reason: String
    let origin: SessionEndOrigin
    let controlSilenceMs: Int
    let controlError: String?
    let media: MediaDiagnostics.Summary?
    // Absent from older entries and clients without an app-level trace.
    var attemptID: UUID?
    var endedAtMs: Int64?
}
#endif
