#if DAYLIGHT_SESSION_DIAGNOSTICS
@testable import DaylightDirect
import Foundation
import Testing

struct SessionDiagnosticsTests {
    @Test func controlWritesSeparateLocalCompletionsFromMissingAndFailedCallbacks() throws {
        let start = ContinuousClock.now
        var trace = ControlWriteDiagnostics()
        let request = ClientMessage.media(Data([1, 1, 1, 1, 2, 3, 4]))
        let report = ClientMessage.media(Data([1, 2] + Array(repeating: 0, count: 28)))
        #expect(trace.attempt(.ping(1), at: start) == nil)
        #expect(trace.attempt(.media(Data([1, 6])), at: start) == nil)
        #expect(trace.attempt(.media(Data([1, 1])), at: start) == nil)
        #expect(trace.attempt(.media(Data([2, 1, 1, 1, 2, 3, 4])), at: start) == nil)

        let first = trace.attempt(request, at: start)
        let feedback = trace.attempt(report, at: start)
        trace.complete(try #require(feedback), succeeded: false, at: start + .milliseconds(10))
        trace.complete(try #require(first), succeeded: true, at: start + .milliseconds(50))
        _ = trace.attempt(request, at: start + .milliseconds(250))
        let summary = trace.summary(at: start + .seconds(1))
        #expect(summary.requests == .init(attempted: 2, processed: 1, errors: 0, outstanding: 1,
                                          lastAttemptAgeMs: 750, lastProcessedAgeMs: 950))
        #expect(summary.feedback == .init(attempted: 1, processed: 0, errors: 1, outstanding: 0,
                                          lastAttemptAgeMs: 1000, lastProcessedAgeMs: nil))
        var event = SessionDiagnosticEvent(endedAt: Date(timeIntervalSince1970: 100), durationMs: 1000,
                                           reason: "timedOut", origin: .media, controlSilenceMs: 900,
                                           controlError: nil, media: nil)
        let older = try JSONEncoder().encode(event)
        #expect(try JSONDecoder().decode(SessionDiagnosticEvent.self, from: older).controlWrites == nil)
        event.controlWrites = summary
        let data = try JSONEncoder().encode(event)
        #expect(try JSONDecoder().decode(SessionDiagnosticEvent.self, from: data) == event)
    }

    @Test func benchmarkTraceIsBoundedAndUsesRelativeTimes() throws {
        let start = ContinuousClock.now
        let media = MediaDiagnostics(traceKeyframes: true)
        for index in 0...300 {
            media.record(.request, picture: UInt32(index), at: start + .milliseconds(index))
        }
        media.update(decoded: 1, awaitingKeyframe: false, assemblyNeedsKeyframe: true, lastVideo: start, at: start)
        let summary = media.summary(at: start + .milliseconds(333))
        let events = try #require(summary.keyframeTrace)
        #expect(events.count == 256)
        #expect(events.first?.picture == 45)
        #expect(events.last?.ageMs == 33)
        #expect(summary.assemblyNeedsKeyframe == true)
        #expect(!summary.awaitingKeyframe)
        let bytes = try JSONEncoder().encode(summary)
        #expect(bytes.count < 16 * 1024)
        #expect(try JSONDecoder().decode(MediaDiagnostics.Summary.self, from: bytes) == summary)
    }

    @Test func tracingRequiresOptIn() {
        let media = MediaDiagnostics()
        media.record(.assembled, picture: 1)
        media.update(decoded: 0, awaitingKeyframe: true, assemblyNeedsKeyframe: false, lastVideo: nil, at: .now)
        let summary = media.summary(at: .now)
        #expect(summary.assemblyNeedsKeyframe == nil)
        #expect(summary.keyframeTrace == nil)
    }

    @Test func retainsSixSecondsOfProgressAndShortSpikes() throws {
        let media = MediaDiagnostics()
        let start = ContinuousClock.now
        func record(_ tick: Int, waiting: Bool = false, queue: Int = 3) {
            let now = start + .milliseconds(tick * 100)
            media.update(decoded: tick, awaitingKeyframe: waiting, lastVideo: now, at: now)
            media.report(newest: UInt32(tick * 100), datagrams: UInt32(tick * 100 - 1), queueMs: queue,
                         skipped: 2, refused: 1, discarded: 3, overflows: 1, at: now)
        }
        for tick in 1...100 {
            record(tick, waiting: tick == 97, queue: tick == 98 ? 800 : 3)
        }
        let summary = media.summary(at: start + .milliseconds(10_120))
        let recent = try #require(summary.recent)
        #expect(recent.count == 13)
        #expect(recent.first?.decoded == 40)
        #expect(recent.first?.ageMs == 6120)
        #expect(recent.first?.peakQueueMs == 3)
        #expect(recent.last?.decoded == 100)
        #expect(recent.last?.ageMs == 120)
        #expect(recent.last?.datagrams == 9999)
        #expect(recent.last?.newest == 10000)
        #expect(recent.last?.peakQueueMs == 800)
        #expect(recent.last?.awaitedKeyframe == true)
        #expect(!summary.awaitingKeyframe)
        let data = try JSONEncoder().encode(summary)
        #expect(data.count < 3 * 1024)
        #expect(try JSONDecoder().decode(MediaDiagnostics.Summary.self, from: data) == summary)

        record(200)
        let resumed = media.summary(at: start + .seconds(20))
        #expect(resumed.recent?.count == 1)
        #expect(resumed.recent?.last?.peakQueueMs == 3)
        #expect(resumed.recent?.last?.awaitedKeyframe == false)
    }

    @Test func readsSummariesRecordedBeforeMediaHistory() throws {
        let bytes = Data(#"{"decoded":120,"awaitingKeyframe":false,"decodeAgeMs":50,"videoAgeMs":20}"#.utf8)
        let summary = try JSONDecoder().decode(MediaDiagnostics.Summary.self, from: bytes)
        #expect(summary.recent == nil)
        #expect(summary.decoded == 120)
    }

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
