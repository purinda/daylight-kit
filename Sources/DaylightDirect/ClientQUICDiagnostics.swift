#if DAYLIGHT_SESSION_DIAGNOSTICS && (targetEnvironment(simulator) || os(macOS))
import Foundation
import Network

/// Only for paired benchmark traces. Path counters on a multiplexed QUIC
/// connection may include other streams. Neither application bytes nor a
/// successful write callback proves receipt at the host.
struct ClientQUICSample: Codable, Equatable, Sendable {
    var fromAgeMs = 0, toAgeMs = 0
    let durationMs, smoothedRTTMs, rttVarianceMs: Double
    let sentPackets, receivedPackets, sentBytes, receivedBytes, retransmittedBytes: UInt64
    let applicationSentBytes, applicationReceivedBytes: UInt64
    // Cumulative control writes through the end of this reporting interval.
    let requestsAttempted, requestsProcessed, feedbackAttempted, feedbackProcessed: Int
}

/// Keep the most recent 24 seconds, even if callbacks arrive out of order.
struct ClientQUICHistory {
    private(set) var truncated = false
    private var entries: [(from: ContinuousClock.Instant, to: ContinuousClock.Instant, sample: ClientQUICSample)] = []

    mutating func append(_ sample: ClientQUICSample, from: ContinuousClock.Instant, to: ContinuousClock.Instant) {
        guard sample.durationMs.isFinite, sample.smoothedRTTMs.isFinite, sample.rttVarianceMs.isFinite else { return }
        let index = entries.lastIndex { $0.from < from }.map { $0 + 1 } ?? 0
        entries.insert((from, to, sample), at: index)
        if entries.count > 96 {
            truncated = true
            entries.removeFirst()
        }
    }

    func summary(at now: ContinuousClock.Instant) -> [ClientQUICSample] {
        entries.map { entry in
            var sample = entry.sample
            sample.fromAgeMs = milliseconds(entry.from.duration(to: now))
            sample.toAgeMs = milliseconds(entry.to.duration(to: now))
            return sample
        }
    }
}

/// Confined to the client's serial control queue. Never hold up teardown
/// waiting for a report. A slow collector leaves a gap in the trace.
final class ClientQUICDiagnostics: @unchecked Sendable {
    private let timer: any DispatchSourceTimer
    private var pending: (from: ContinuousClock.Instant, report: NWConnection.PendingDataTransferReport)?
    private var collecting = 0
    private(set) var history = ClientQUICHistory()

    static func enabled(in environment: [String: String]) -> Bool {
        environment["DAYLIGHT_BENCHMARK"] == "1" && environment["DAYLIGHT_BENCHMARK_CLIENT_TRACE"] == "1"
    }

    init(_ stream: NWConnection, on queue: DispatchQueue,
         writes: @escaping @Sendable (ContinuousClock.Instant) -> ControlWriteDiagnostics.Summary?) {
        dispatchPrecondition(condition: .onQueue(queue))
        timer = DispatchSource.makeTimerSource(queue: queue)
        if stream.state == .ready { pending = (.now, stream.startDataTransferReport()) }
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self, weak stream] in
            guard let self, let stream else { return }
            let now = ContinuousClock.now
            if let (from, report) = self.pending, let counts = writes(now) {
                self.collecting += 1
                report.collect(queue: queue) { [weak self] data in
                    guard let self else { return }
                    self.collecting -= 1
                    let path = data.aggregatePathReport
                    self.history.append(ClientQUICSample(
                        durationMs: data.duration * 1000,
                        smoothedRTTMs: path.transportSmoothedRTT * 1000,
                        rttVarianceMs: path.transportRTTVariance * 1000,
                        sentPackets: path.sentIPPacketCount, receivedPackets: path.receivedIPPacketCount,
                        sentBytes: path.sentTransportByteCount, receivedBytes: path.receivedTransportByteCount,
                        retransmittedBytes: path.retransmittedTransportByteCount,
                        applicationSentBytes: path.sentApplicationByteCount,
                        applicationReceivedBytes: path.receivedApplicationByteCount,
                        requestsAttempted: counts.requests.attempted, requestsProcessed: counts.requests.processed,
                        feedbackAttempted: counts.feedback.attempted, feedbackProcessed: counts.feedback.processed
                    ), from: from, to: now)
                }
            }
            self.pending = self.collecting < 4 && stream.state == .ready ? (now, stream.startDataTransferReport()) : nil
        }
        timer.activate()
    }

    deinit { timer.cancel() }
}
#endif
