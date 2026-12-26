#if DAYLIGHT_SESSION_DIAGNOSTICS
@testable import DaylightDirect
import Foundation
import Testing

struct SessionDiagnosticsTests {
    @Test func distinguishesVideoArrivalFromDecoderProgress() {
        let media = MediaDiagnostics()
        let start = ContinuousClock.now
        let later = start + .seconds(5)
        #expect(media.summary(at: start).decodeAgeMs == nil)
        #expect(media.summary(at: start).videoAgeMs == nil)
        media.update(decoded: 7, awaitingKeyframe: false, lastVideo: start, at: start)
        media.update(decoded: 7, awaitingKeyframe: true, lastVideo: later - .milliseconds(35), at: later)
        media.failed(.pictureStall)
        media.failed(.datagramClosed)
        let summary = media.summary(at: later)
        #expect(summary.failure == .pictureStall)
        #expect(summary.awaitingKeyframe)
        #expect(summary.decodeAgeMs == 5000)
        #expect(summary.videoAgeMs == 35)
    }

    @Test func retainsMediaFailureWhenTheHostEndsTheSessionDuringGrace() throws {
        let media = MediaDiagnostics()
        media.failed(.datagramClosed)
        let event = SessionDiagnosticEvent(endedAt: Date(timeIntervalSince1970: 100),
                                           durationMs: 4200, reason: "hostStopped", origin: .host,
                                           controlSilenceMs: 0, controlError: nil, media: media.summary(at: .now))
        let data = try JSONEncoder().encode(event)
        #expect(try JSONDecoder().decode(SessionDiagnosticEvent.self, from: data) == event)
    }
}
#endif
