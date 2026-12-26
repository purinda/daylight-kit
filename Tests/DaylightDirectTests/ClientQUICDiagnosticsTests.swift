#if DAYLIGHT_SESSION_DIAGNOSTICS && (targetEnvironment(simulator) || os(macOS))
@testable import DaylightDirect
import Foundation
import Testing

struct ClientQUICDiagnosticsTests {
    @Test func onlyExplicitBenchmarkRunsCollectTransfers() {
        let benchmark = "DAYLIGHT_BENCHMARK", trace = "DAYLIGHT_BENCHMARK_CLIENT_TRACE"
        #expect(!ClientQUICDiagnostics.enabled(in: [:]))
        #expect(!ClientQUICDiagnostics.enabled(in: [benchmark: "1"]))
        #expect(!ClientQUICDiagnostics.enabled(in: [trace: "1"]))
        #expect(!ClientQUICDiagnostics.enabled(in: [benchmark: "1", trace: "0"]))
        #expect(ClientQUICDiagnostics.enabled(in: [benchmark: "1", trace: "1"]))
    }

    @Test func retainsNewestIntervalsByTimeAndPreservesLegacyEvents() throws {
        var event = SessionDiagnosticEvent(endedAt: Date(timeIntervalSince1970: 100), durationMs: 25000,
                                           reason: "timedOut", origin: .media, controlSilenceMs: 90,
                                           controlError: nil, media: nil)
        let previous = try JSONEncoder().encode(event)
        #expect(!String(decoding: previous, as: UTF8.self).contains("clientQUIC"))
        #expect(!String(decoding: previous, as: UTF8.self).contains("clientEndUptimeMs"))
        #expect(try JSONDecoder().decode(SessionDiagnosticEvent.self, from: previous) == event)

        let start = ContinuousClock.now
        var trace = ClientQUICHistory()
        for index in (0..<100).reversed() {
            let from = start + .milliseconds(250 * index)
            trace.append(ClientQUICSample(
                durationMs: 250.123, smoothedRTTMs: 20.12, rttVarianceMs: 3.04,
                sentPackets: 65, receivedPackets: 1234, sentBytes: 3456, receivedBytes: 1234567,
                retransmittedBytes: 12, applicationSentBytes: 100, applicationReceivedBytes: 110,
                requestsAttempted: index, requestsProcessed: index, feedbackAttempted: 200, feedbackProcessed: 190
            ), from: from, to: from + .milliseconds(250))
        }
        let samples = trace.summary(at: start + .milliseconds(25042))
        #expect(trace.truncated)
        #expect(samples.map(\.requestsAttempted) == Array(4..<100))
        #expect(samples.first?.fromAgeMs == 24042)
        #expect(samples.last?.toAgeMs == 42)
        event.clientEndUptimeMs = 123456
        event.clientQUIC = samples
        let bytes = try JSONEncoder().encode(event)
        #expect(bytes.count < 40 * 1024)
        #expect(try JSONDecoder().decode(SessionDiagnosticEvent.self, from: bytes) == event)

        // Force the same size pressure as a session with full media traces.
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        event.clientQUIC = samples + samples
        event.clientQUICTruncated = false
        try SessionLog.append(event, to: file)
        let cache = try Data(contentsOf: file)
        #expect(cache.count <= 64 * 1024)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let restored = try #require(try decoder.decode([SessionDiagnosticEvent].self, from: cache).first)
        #expect(restored.clientQUICTruncated == true)
        #expect(restored.clientQUIC?.last == samples.last)
        #expect(restored.clientEndUptimeMs == event.clientEndUptimeMs)
    }
}
#endif
