import Foundation
import os
@testable import DaylightMedia

/// Stands in for a session's media link. It hands over what a test gives
/// it, one datagram for each time it is asked, and keeps what the receiver
/// tells the Mac: its reports of how the media is arriving apart from the
/// rest, since one goes every time the receiver looks at the clock.
final class SyntheticTransport: MediaTransport {
    private struct State {
        var datagrams: [Data?] = []
        var asking: (@Sendable (Data?) -> Void)?
        var askedAhead = false
        var sent: [Data] = []
        var reports: [Data] = []
        var failures = 0
        var inputPaused = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// The desktop was ended because its media couldn't go on.
    let failures: AsyncStream<Void>
    private let failing: AsyncStream<Void>.Continuation
    /// What the Mac is told about the media, as it is told, but for the
    /// reports.
    let messages: AsyncStream<Data>
    private let sending: AsyncStream<Data>.Continuation

    private let refusedKind: UInt8?

    init(refusing kind: UInt8? = nil) {
        refusedKind = kind
        (failures, failing) = AsyncStream.makeStream()
        (messages, sending) = AsyncStream.makeStream()
    }

    /// Whether a message is a report of how the media is arriving.
    private static func isReport(_ message: Data) -> Bool {
        message.count >= 2 && message[message.startIndex + 1] == 2
    }

    func receiveDatagram(_ completion: @escaping @Sendable (Data?) -> Void) {
        state.withLock {
            if $0.asking != nil { $0.askedAhead = true }
            $0.asking = completion
        }
        handOver()
    }

    func send(_ message: Data) -> Bool {
        if let refusedKind, message.starts(with: [1, refusedKind]) { return false }
        guard !Self.isReport(message) else {
            state.withLock { $0.reports.append(message) }
            return true
        }
        state.withLock { $0.sent.append(message) }
        sending.yield(message)
        return true
    }

    var inputPaused: Bool { state.withLock(\.inputPaused) }

    func pauseInput(_ paused: Bool) {
        state.withLock { $0.inputPaused = paused }
    }

    func fail() {
        state.withLock { $0.failures += 1 }
        failing.yield()
    }

    func give(_ datagrams: [Data?]) {
        state.withLock { $0.datagrams += datagrams }
        handOver()
    }

    private func handOver() {
        let next = state.withLock { state -> (@Sendable () -> Void)? in
            guard let asking = state.asking, !state.datagrams.isEmpty else { return nil }
            state.asking = nil
            let datagram = state.datagrams.removeFirst()
            return { asking(datagram) }
        }
        next?()
    }

    var isAsked: Bool { state.withLock { $0.asking != nil } }
    var hasFailed: Bool { state.withLock { $0.failures > 0 } }

    /// Returns once everything given has been read: the receiver asks for
    /// the next datagram only when it has dealt with the last. A receiver
    /// that has stopped never asks, so this gives up when the test is
    /// cancelled, as one that runs out of time is.
    func drained() async {
        while !state.withLock({ $0.asking != nil && $0.datagrams.isEmpty }), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// It was asked for one datagram before it had given another.
    var wasAskedAhead: Bool { state.withLock(\.askedAhead) }
    /// Everything the Mac has been told so far, but for the reports.
    var sent: [Data] { state.withLock(\.sent) }
    /// Every report of how the media is arriving so far.
    var reports: [Data] { state.withLock(\.reports) }

    /// The next `count` things the Mac is told.
    func nextMessages(_ count: Int) async -> [Data] {
        await messages.prefix(count).reduce(into: []) { $0.append($1) }
    }

    /// How many times the desktop has been ended that nothing has waited
    /// for.
    func failed() async -> Int {
        failing.finish()
        return await failures.reduce(0) { count, _ in count + 1 }
    }

    /// A packet as it comes on the link: 1 for video, 2 for sound. Every
    /// one has the same sequence number and time unless a test gives it
    /// others.
    static func datagram(_ channel: UInt8, _ packet: Data, sequence: UInt32 = 1, sent: UInt32 = 1) -> Data {
        var bytes = Data([1, channel])
        for field in [sequence, sent] { withUnsafeBytes(of: field.bigEndian) { bytes.append(contentsOf: $0) } }
        return bytes + packet
    }

    /// The datagrams of a picture's packets, block by block.
    static func datagrams(_ packets: [[Data]]) -> [Data?] {
        packets.flatMap(\.self).map { datagram(1, $0) }
    }
}
