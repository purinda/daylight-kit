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
/// sampling timer of its own. The optional benchmark trace records recovery
/// events only, never individual video packets or ordinary decoded frames.
package final class MediaDiagnostics: Sendable {
    private struct Sample {
        var decoded = 0
        var lastDecode: ContinuousClock.Instant?
        var lastVideo: ContinuousClock.Instant?
        var awaitingKeyframe = false
        var failure: MediaEndCause?
        var assemblyNeedsKeyframe: Bool?
        var keyframes: [(time: ContinuousClock.Instant, kind: KeyframeKind, picture: UInt32?)] = []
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

    /// Request carries the newest picture reported to the host. Overflow
    /// carries the picture that found the waiting queue full. Other events
    /// carry the exact keyframe number shared with the host packetizer.
    package enum KeyframeKind: Int, Codable, Sendable {
        case request = 1, assembled = 2, decoded = 3, discarded = 4, refused = 5, overflow = 6
    }

    struct KeyframeEvent: Codable, Sendable, Equatable {
        let ageMs: Int
        let kind: KeyframeKind
        let picture: UInt32?
    }

    /// A candidate until joined against the host's queued keyframe IDs.
    /// A missing first packet can leave the picture type unknown.
    package struct RecoveryPicture: Codable, Sendable, Equatable {
        package let picture: UInt32
        package let blocks: Int
        package var firstAgeMs = 0, lastAgeMs = 0
        package var required = 0, seenBlocks = 0, data = 0, parity = 0
        package var shortfall = 0, late = 0, rejected = 0, duplicate = 0
        package var assembled = false

        package init(picture: UInt32, blocks: Int) {
            self.picture = picture
            self.blocks = blocks
        }
    }

    package protocol RecoveryTrace: Sendable {
        func summary(at now: ContinuousClock.Instant) -> (pictures: [RecoveryPicture], truncated: Bool)
    }

    struct Summary: Codable, Sendable, Equatable {
        let decoded: Int
        let decodeAgeMs: Int?
        let videoAgeMs: Int?
        let awaitingKeyframe: Bool
        let failure: MediaEndCause?
        let recent: [Report]?
        let assemblyNeedsKeyframe: Bool?
        let keyframeTrace: [KeyframeEvent]?
        var recoveryPictures: [RecoveryPicture]?
        var recoveryTruncated: Bool?
    }

    package var failure: MediaEndCause? { sample.withLock(\.failure) }

    private let sample = OSAllocatedUnfairLock(initialState: Sample())

    package let traceKeyframes: Bool

    private let recoveryTrace: (any RecoveryTrace)?

    package init(traceKeyframes: Bool = false, recoveryTrace: (any RecoveryTrace)? = nil) {
        self.traceKeyframes = traceKeyframes
        self.recoveryTrace = recoveryTrace
    }

    package func record(_ kind: KeyframeKind, picture: UInt32?, at now: ContinuousClock.Instant = .now) {
        guard traceKeyframes else { return }
        sample.withLock {
            if $0.keyframes.count == 256 { $0.keyframes.removeFirst() }
            $0.keyframes.append((now, kind, picture))
        }
    }

    package func update(decoded: Int, awaitingKeyframe: Bool, assemblyNeedsKeyframe: Bool? = nil,
                        lastVideo: ContinuousClock.Instant?,
                        at now: ContinuousClock.Instant) {
        sample.withLock {
            if decoded != $0.decoded { $0.lastDecode = now }
            $0.decoded = decoded
            $0.lastVideo = lastVideo
            $0.awaitingKeyframe = awaitingKeyframe
            if traceKeyframes { $0.assemblyNeedsKeyframe = assemblyNeedsKeyframe }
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
        let recovery = recoveryTrace?.summary(at: now)
        return sample.withLock { state in
            Summary(decoded: state.decoded,
                    decodeAgeMs: state.lastDecode.map { milliseconds($0.duration(to: now)) },
                    videoAgeMs: state.lastVideo.map { milliseconds($0.duration(to: now)) },
                    awaitingKeyframe: state.awaitingKeyframe, failure: state.failure,
                    recent: state.recent.map { entry in
                        var report = entry.report
                        report.ageMs = milliseconds(entry.time.duration(to: now))
                        return report
                    },
                    assemblyNeedsKeyframe: state.assemblyNeedsKeyframe,
                    keyframeTrace: traceKeyframes ? state.keyframes.map {
                        KeyframeEvent(ageMs: milliseconds($0.time.duration(to: now)),
                                      kind: $0.kind, picture: $0.picture)
                    } : nil,
                    recoveryPictures: recovery?.pictures, recoveryTruncated: recovery?.truncated)
        }
    }
}

func milliseconds(_ duration: Duration) -> Int {
    max(0, Int((duration / .milliseconds(1)).rounded()))
}

/// Owned by the serial control queue. Count only the two media writes that
/// drive recovery. A successful local callback does not establish delivery.
struct ControlWriteDiagnostics {
    enum Kind: Sendable { case request, feedback }

    struct Counts: Codable, Sendable, Equatable {
        let attempted, processed, errors, outstanding: Int
        let lastAttemptAgeMs, lastProcessedAgeMs: Int?
    }

    struct Summary: Codable, Sendable, Equatable {
        let requests, feedback: Counts
    }

    private struct Progress {
        var attempted = 0, processed = 0, errors = 0
        var lastAttempt, lastProcessed: ContinuousClock.Instant?

        func counts(at now: ContinuousClock.Instant) -> Counts {
            Counts(attempted: attempted, processed: processed, errors: errors,
                   outstanding: attempted - processed - errors,
                   lastAttemptAgeMs: lastAttempt.map { milliseconds($0.duration(to: now)) },
                   lastProcessedAgeMs: lastProcessed.map { milliseconds($0.duration(to: now)) })
        }
    }

    private var writes: [Kind: Progress] = [:]

    /// Recognise the v1 media envelope without keeping any payload.
    mutating func attempt(_ message: ClientMessage, at now: ContinuousClock.Instant) -> Kind? {
        guard case .media(let payload) = message, payload.first == 1 else { return nil }
        let kind: Kind
        switch (payload.dropFirst().first, payload.count) {
        case (1, 7): kind = .request
        case (2, 30): kind = .feedback
        default: return nil
        }
        writes[kind, default: Progress()].attempted += 1
        writes[kind]?.lastAttempt = now
        return kind
    }

    mutating func complete(_ kind: Kind, succeeded: Bool, at now: ContinuousClock.Instant) {
        if succeeded {
            writes[kind]?.processed += 1
            writes[kind]?.lastProcessed = now
        } else {
            writes[kind]?.errors += 1
        }
    }

    func summary(at now: ContinuousClock.Instant) -> Summary {
        Summary(requests: writes[.request, default: Progress()].counts(at: now),
                feedback: writes[.feedback, default: Progress()].counts(at: now))
    }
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
    var controlWrites: ControlWriteDiagnostics.Summary?
    #if targetEnvironment(simulator) || os(macOS)
    var clientQUIC: [ClientQUICSample]?
    var clientQUICTruncated: Bool?
    var clientEndUptimeMs: Int?
    #endif
}
#endif
