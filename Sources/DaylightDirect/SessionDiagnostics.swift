import Foundation
import os

/// Several local decisions and remote messages share the same wire reason.
enum SessionEndOrigin: String, Codable, Sendable {
    case clientStop, host, controlClosed, controlTimeout, controlBacklog, protocolError, media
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
    }

    struct Summary: Codable, Sendable, Equatable {
        let decoded: Int
        let decodeAgeMs: Int?
        let videoAgeMs: Int?
        let awaitingKeyframe: Bool
        let failure: MediaEndCause?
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

    package func failed(_ cause: MediaEndCause) {
        sample.withLock { if $0.failure == nil { $0.failure = cause } }
    }

    func summary(at now: ContinuousClock.Instant) -> Summary {
        sample.withLock { state in
            Summary(decoded: state.decoded,
                    decodeAgeMs: state.lastDecode.map { milliseconds($0.duration(to: now)) },
                    videoAgeMs: state.lastVideo.map { milliseconds($0.duration(to: now)) },
                    awaitingKeyframe: state.awaitingKeyframe, failure: state.failure)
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
}
#endif
