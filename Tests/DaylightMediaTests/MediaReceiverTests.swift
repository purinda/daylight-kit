import DaylightDirect
import Foundation
import os
import Testing
@testable import DaylightMedia

@Suite(.timeLimit(.minutes(1))) struct MediaReceiverTests {
    /// Hands over what a test gives it, one for each time it is asked.
    private final class SyntheticSource: DatagramSource {
        private struct State {
            var datagrams: [Data?] = []
            var asking: (@Sendable (Data?) -> Void)?
            var askedAhead = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        /// The desktop was ended because its media couldn't go on.
        let failures: AsyncStream<Void>
        private let failing: AsyncStream<Void>.Continuation

        init() { (failures, failing) = AsyncStream.makeStream() }

        func receiveDatagram(_ completion: @escaping @Sendable (Data?) -> Void) {
            state.withLock {
                if $0.asking != nil { $0.askedAhead = true }
                $0.asking = completion
            }
            handOver()
        }

        func fail() { failing.yield() }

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
        /// It was asked for one datagram before it had given another.
        var wasAskedAhead: Bool { state.withLock(\.askedAhead) }

        /// Every ending so far.
        func failed() async -> Int {
            failing.finish()
            return await failures.reduce(0) { count, _ in count + 1 }
        }
    }

    private struct Receiving {
        let source = SyntheticSource()
        let receiver: MediaReceiver
        let pictures: AsyncStream<EncodedPicture>

        init() {
            let (pictures, showing) = AsyncStream.makeStream(of: EncodedPicture.self)
            self.pictures = pictures
            receiver = MediaReceiver(codec: .h264, from: source) { showing.yield($0) }
            receiver.start()
        }

        func next(_ count: Int) async -> [Data] {
            await pictures.prefix(count).reduce(into: []) { $0.append($1.bytes) }
        }
    }

    private static func datagram(_ channel: UInt8, _ packet: Data) -> Data {
        Data([1, channel, 0, 0, 0, 1, 0, 0, 0, 1]) + packet
    }

    private static func picture(_ seed: UInt64, _ video: inout SyntheticVideo) -> (bytes: Data, datagrams: [Data?]) {
        let bytes = SyntheticVideo.picture(3000, isKeyframe: true, seed: seed)
        return (bytes, video.packets(of: bytes, isKeyframe: true).flatMap(\.self).map { datagram(1, $0) })
    }

    @Test func givesOutPicturesInOrder() async {
        let receiving = Receiving()
        var video = SyntheticVideo()
        let first = Self.picture(1, &video), second = Self.picture(2, &video)
        // However much sound comes first, it isn't taken for bad video.
        receiving.source.give((0..<300).map { _ in Self.datagram(2, Data(count: 140)) } + first.datagrams)
        // Two of its packets are lost, and there is sound between the rest.
        receiving.source.give(second.datagrams.dropFirst(2).flatMap { [$0, Self.datagram(2, Data([1]))] })
        #expect(await receiving.next(2) == [first.bytes, second.bytes])
        #expect(!receiving.source.wasAskedAhead)
        receiving.receiver.stop()
        #expect(await receiving.source.failed() == 0)
    }

    @Test func endsTheDesktopWhenNothingCanBeRead() async {
        let receiving = Receiving()
        var video = SyntheticVideo()
        // A version the kit doesn't know, and a packet that isn't one.
        let unreadable = [Data([2, 1]) + Data(count: 100), Self.datagram(1, Data(count: 100))]
        let almost = (0..<MediaReceiver.mostUnreadable - 1).map { unreadable[$0 % 2] }
        let first = Self.picture(1, &video), second = Self.picture(2, &video), missed = Self.picture(3, &video)
        // One that can be read starts the count again.
        receiving.source.give(almost + first.datagrams + almost + second.datagrams)
        #expect(await receiving.next(2) == [first.bytes, second.bytes])
        receiving.source.give(almost + [unreadable[0]] + missed.datagrams)
        for await _ in receiving.source.failures { break }
        #expect(!receiving.source.isAsked)
    }

    @Test func endsTheDesktopWhenNoMoreCanCome() async {
        let receiving = Receiving()
        receiving.source.give([nil])
        for await _ in receiving.source.failures { break }
        #expect(!receiving.source.isAsked)
    }

    @Test func givesOutNothingOnceStopped() async throws {
        let receiving = Receiving()
        var video = SyntheticVideo()
        receiving.receiver.stop()
        receiving.source.give(Self.picture(1, &video).datagrams + [nil])
        // It had asked for one already, and asks for no more.
        try await Task.sleep(for: .milliseconds(100))
        #expect(!receiving.source.isAsked)
        #expect(await receiving.source.failed() == 0)
    }

    /// The session lets go of its media when it ends, with a datagram still
    /// asked for.
    @Test func isLetGoOfWhileItWaits() {
        let source = SyntheticSource()
        weak var receiver: MediaReceiver?
        do {
            let made = MediaReceiver(codec: .h264, from: source) { _ in }
            made.start()
            receiver = made
        }
        #expect(source.isAsked)
        #expect(receiver == nil)
        source.give([nil])
    }
}
