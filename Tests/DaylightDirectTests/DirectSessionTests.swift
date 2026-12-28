@testable import DaylightDirect
import DaylightIdentity
import DaylightInput
import Foundation
import Network
import Testing

/// A session against a stand-in host on loopback, whose side each test
/// plays, byte by byte.
struct DirectSessionTests {
    private typealias Message = SyntheticLinkHost.Message
    /// Longer than any test, so that it never runs out.
    private static let never = Duration.seconds(600)
    /// Waits for nothing but the host, which each test is.
    private static let patient = SessionTiming(launch: never, ping: never, silence: never, lost: never,
                                               grace: .milliseconds(300))
    private static let request = LaunchRequest(width: 2560, height: 1440, frameRate: 60, allowsHEVC: true, audio: true,
                                               startBitrate: 40_000, maximumBitrate: 60_000,
                                               sharing: [.sendText, .receiveText, .sendFiles])!
    /// The host's answer to it: HEVC with sound, taking input, and sharing
    /// text and files its own way.
    private static let reply = Data([1, 1, 3, 0x0A, 0, 0x05, 0xA0, 0, 60, 0, 0, 0x9C, 0x40, 0, 0, 0xEA, 0x60, 0b1011])

    /// Everything a test needs, kept until it is done.
    private struct Desk {
        let host: SyntheticLinkHost
        let link: DirectLink
        let peer: SyntheticLinkHost.Peer
    }

    /// Gives `body` a link and the host's end of it, and closes both after.
    private func withLink(_ body: (Desk) async throws -> Void) async throws {
        let hostIdentity = try DeviceIdentity.generate(), device = try DeviceIdentity.generate()
        let host = try await SyntheticLinkHost(hostIdentity, for: device.certificate)
        defer { host.stop() }
        let link = try await LinkOpening.open(to: host.endpoint, from: .hostPort(host: .ipv4(.loopback), port: .any),
                                              as: device, expecting: hostIdentity.certificate, timeout: Self.never)
        var peers = host.peers.makeAsyncIterator()
        let desk = Desk(host: host, link: link, peer: try #require(await peers.next()))
        try await promptly { try await body(desk) }
    }

    /// Launches over the link while the host answers with `answer`, and
    /// checks that the launch came first.
    private func launch(
        _ desk: Desk, timing: SessionTiming = patient,
        _ answer: (SyntheticLinkHost.Peer) -> Void = { $0.send(0x02, reply) }
    ) async throws -> DirectSession {
        async let session = DirectSession.launch(Self.request, over: desk.link, timing: timing)
        #expect(await desk.peer.next() == Message(kind: 0x01, payload: Self.request.wire))
        answer(desk.peer)
        return try await session
    }

    /// Launches and plays, and reads the play message.
    private func play(_ desk: Desk, timing: SessionTiming = patient, reply: Data = reply) async throws -> Playing {
        let session = try await launch(desk, timing: timing) { $0.send(0x02, reply) }
        let media = SyntheticMedia(), (endings, end) = AsyncStream.makeStream(of: EndReason.self)
        try await session.play(media) { end.yield($0) }
        #expect(await desk.peer.next() == Message(kind: 0x04, payload: Data([0])))
        return Playing(session: session, media: media, endings: endings, end: end)
    }

    private struct Playing {
        let session: DirectSession
        let media: SyntheticMedia
        let endings: AsyncStream<EndReason>
        let end: AsyncStream<EndReason>.Continuation

        /// Why it ended, once it has.
        func ending() async -> EndReason? { await endings.first { _ in true } }

        /// Every reason given for its ending so far.
        func reasons() async -> [EndReason] {
            end.finish()
            return await endings.reduce(into: []) { $0.append($1) }
        }
    }

    /// Records what the session has it do, in order.
    private final class SyntheticMedia: SessionMedia, @unchecked Sendable {
        enum Call: Equatable { case start, receive(Data), stop }
        // Belongs to the link's queue until the session has ended.
        private(set) var calls: [Call] = []
        let received: AsyncStream<Data>
        private let receiving: AsyncStream<Data>.Continuation

        let cursorRequest: Data?

        init(cursorRequest: Data? = nil) {
            self.cursorRequest = cursorRequest
            (received, receiving) = AsyncStream.makeStream()
        }

        func start() { calls.append(.start) }
        func receive(_ message: Data) {
            calls.append(.receive(message))
            receiving.yield(message)
        }
        func stop() { calls.append(.stop) }
    }

    private func failure(_ launch: () async throws -> DirectSession) async -> LaunchError? {
        do { _ = try await launch() } catch { return error as? LaunchError }
        return nil
    }

    // MARK: Launching

    @Test(.timeLimit(.minutes(1))) func launchesTheDesktopTheHostCommitsTo() async throws {
        try await withLink { desk in
            let session = try await launch(desk)
            #expect(session.reply == (try LaunchReply(wire: Self.reply)))
            // The host can receive files, and this device asks to send.
            #expect(session.reply.sharing == [.sendText, .receiveText, .receiveFiles])
            #expect(session.sharing == [.sendText, .receiveText, .sendFiles])
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: LaunchRefusal.allCases)
    func saysWhyTheHostRefused(_ refusal: LaunchRefusal) async throws {
        try await withLink { desk in
            #expect(await failure { try await launch(desk) { $0.send(0x03, Data([refusal.rawValue])) } }
                    == .refused(refusal))
            #expect(await desk.peer.next() == nil)
        }
    }

    /// Each changes the reply to one that no host gives to the request.
    @Test(.timeLimit(.minutes(1)), arguments: [
        (4, 2), (6, 0xA2), (8, 30), (16, 0x61),
    ] as [(Int, UInt8)]) func refusesADesktopItDidNotAskFor(_ index: Int, _ value: UInt8) async throws {
        try await withLink { desk in
            var reply = Self.reply
            reply[index] = value
            _ = try LaunchReply(wire: reply)
            #expect(await failure { try await launch(desk) { $0.send(0x02, reply) } } == .ended(.protocolError))
            #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([6])))
            #expect(await desk.peer.next() == nil)
        }
    }

    @Test func acceptsOnlyWhatTheRequestAllowed() throws {
        let plain = try #require(LaunchRequest(width: 2560, height: 1440, frameRate: 60, allowsHEVC: false,
                                               audio: false, startBitrate: 40_000, maximumBitrate: 60_000, sharing: []))
        var bytes = Self.reply
        // HEVC and sound, then either alone, then neither.
        let choices: [(UInt8, UInt8, Bool)] = [(1, 3, false), (1, 1, false), (0, 3, false), (0, 1, true)]
        for (codec, bits, answers) in choices {
            (bytes[1], bytes[2]) = (codec, bits)
            let reply = try LaunchReply(wire: bytes)
            #expect(reply.answers(plain) == answers)
            // Everything is allowed there, and nothing need be used.
            #expect(reply.answers(Self.request))
        }
        // A lower bitrate is the host's to choose.
        bytes.replaceSubrange(9..<17, with: [0, 0, 0x27, 0x10, 0, 0, 0x4E, 0x20])
        #expect(try LaunchReply(wire: bytes).answers(plain))
    }

    @Test(.timeLimit(.minutes(1))) func failsWhenTheHostEndsOrBreaksTheLaunch() async throws {
        try await withLink { desk in
            #expect(await failure { try await launch(desk) { $0.send(0x7F, Data([4])) } } == .ended(.hostStopped))
            #expect(await desk.peer.next() == nil)
        }
        try await withLink { desk in
            #expect(await failure { try await launch(desk) { $0.close() } } == .ended(.disconnected))
        }
        // Media, or a message only a client sends, before the reply.
        for kind in [0x20, 0x04] as [UInt8] {
            try await withLink { desk in
                #expect(await failure { try await launch(desk) { $0.send(kind, Data([0])) } } == .ended(.protocolError))
                #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([6])))
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func givesUpOnAHostThatDoesNotAnswerTheLaunch() async throws {
        try await withLink { desk in
            var timing = Self.patient
            timing.launch = .milliseconds(200)
            #expect(await failure { try await launch(desk, timing: timing) { _ in } } == .ended(.timedOut))
            #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([7])))
            #expect(await desk.peer.next() == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func cancellingALaunchTellsTheHost() async throws {
        try await withLink { desk in
            let launching = Task {
                await failure { try await DirectSession.launch(Self.request, over: desk.link, timing: Self.patient) }
            }
            #expect(await desk.peer.next()?.kind == 0x01)
            launching.cancel()
            #expect(await launching.value == .cancelled)
            #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([1])))
            #expect(await desk.peer.next() == nil)
        }
        // One already cancelled asks for nothing.
        try await withLink { desk in
            let late = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await failure {
                    try await DirectSession.launch(Self.request, over: desk.link, timing: Self.patient)
                }
            }
            #expect(await late.value == .cancelled)
            #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([1])))
            #expect(await desk.peer.next() == nil)
        }
    }

    // MARK: Playing

    @Test(.timeLimit(.minutes(1))) func carriesMediaUnreadBothWays() async throws {
        try await withLink { desk in
            let session = try await launch(desk)
            let media = SyntheticMedia(), link = session.mediaLink
            // What comes before the desktop plays reaches no one.
            desk.peer.send(0x20, Data([1]))
            desk.peer.send(0x30, Data(count: 8))
            #expect(await desk.peer.next()?.kind == 0x31)
            try await session.play(media) { _ in }
            #expect(await desk.peer.next() == Message(kind: 0x04, payload: Data([0])))
            // Playing again changes nothing.
            let other = SyntheticMedia()
            try await session.play(other) { _ in }
            let long = Data(repeating: 9, count: 1024)
            desk.peer.send(0x20, long)
            desk.peer.send(0x20, Data([2, 3]))
            var received = media.received.makeAsyncIterator()
            #expect(await received.next() == long)
            #expect(await received.next() == Data([2, 3]))
            #expect(!link.send(Data()) && !link.send(long + Data([1])))
            #expect(link.send(long) && link.send(Data([4])))
            #expect(await desk.peer.next() == Message(kind: 0x20, payload: long))
            #expect(await desk.peer.next() == Message(kind: 0x20, payload: Data([4])))
            // Datagrams, the longest a host sends first.
            for bytes in [Data(repeating: 7, count: 1152), Data([8])] {
                async let datagram = withCheckedContinuation { continuation in
                    link.receiveDatagram { continuation.resume(returning: $0) }
                }
                desk.peer.datagrams.send(content: bytes, completion: .idempotent)
                #expect(await datagram == bytes)
            }
            session.stop()
            #expect(await desk.peer.next()?.kind == 0x7F)
            #expect(media.calls == [.start, .receive(long), .receive(Data([2, 3])), .stop])
            #expect(other.calls.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1))) func sendsCursorOptInImmediatelyBeforePlayOnlyWithInputPermission() async throws {
        for allowed in [false, true] {
            try await withLink { desk in
                var reply = Self.reply
                if !allowed { reply[2] = 2 }
                let session = try await launch(desk) { $0.send(0x02, reply) }
                let request = Data([1, 6])
                try await session.play(SyntheticMedia(cursorRequest: request)) { _ in }
                if allowed { #expect(await desk.peer.next() == Message(kind: 0x20, payload: request)) }
                #expect(await desk.peer.next() == Message(kind: 0x04, payload: Data([0])))
                session.stop()
                #expect(await desk.peer.next()?.kind == 0x7F)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        (FileDestination.macDownloads, SharingDirections.receiveFiles, SharingDirections.sendFiles, UInt8(1)),
        (.iPhoneReceived, .all, .all, 2),
        (.iPadReceived, .receiveFiles, .sendFiles, 3),
        (nil, .all, .all, nil),
        (.iPhoneReceived, .sendFiles, .all, nil),
        (.iPadReceived, .all, .receiveFiles, nil),
        (.macDownloads, [], [], nil),
    ] as [(FileDestination?, SharingDirections, SharingDirections, UInt8?)])
    func advertisesTheFolderOnceAfterPlayOnlyForAgreedIncomingFiles(
        _ folder: FileDestination?, _ client: SharingDirections, _ host: SharingDirections, _ code: UInt8?
    ) async throws {
        try await withLink { desk in
            let request = try #require(LaunchRequest(width: 2560, height: 1440, frameRate: 60, allowsHEVC: true,
                                                     audio: true, startBitrate: 40_000, maximumBitrate: 60_000,
                                                     sharing: client))
            async let pending = DirectSession.launch(request, over: desk.link, fileDestination: folder)
            #expect(await desk.peer.next() == Message(kind: 0x01, payload: request.wire))
            var reply = Self.reply
            reply[17] = host.rawValue
            // File delivery is independent of permission to control the Mac.
            if folder == .iPadReceived { reply[2] = 2 }
            desk.peer.send(0x02, reply)
            let session = try await pending
            let cursor = Data([1, 6])
            try await session.play(SyntheticMedia(cursorRequest: cursor)) { _ in }
            if session.reply.inputAllowed {
                #expect(await desk.peer.next() == Message(kind: 0x20, payload: cursor))
            }
            #expect(await desk.peer.next() == Message(kind: 0x04, payload: Data([0])))
            if let code {
                #expect(await desk.peer.next() == Message(kind: 0x20, payload: Data([1, 15, code])))
            }
            // A duplicate play must neither repeat the hint nor wait for an acknowledgement.
            try await session.play(SyntheticMedia()) { _ in }
            session.stop()
            #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([1])))
        }
    }

    @Test(.timeLimit(.minutes(1))) func sendsInputInOrderWhileTheDesktopPlays() async throws {
        let press = try InputMessage.press(0x04, modifiers: .shift)
        #expect(press.count > 2)
        try await withLink { desk in
            let session = try await launch(desk)
            #expect(!session.send(press))
            try await session.play(SyntheticMedia()) { _ in }
            #expect(await desk.peer.next()?.kind == 0x04)
            #expect(session.send(press))
            for message in press {
                #expect(await desk.peer.next() == Message(kind: 0x10, payload: message.bytes))
            }
            session.stop()
            #expect(await desk.peer.next()?.kind == 0x7F)
            #expect(!session.send(press))
        }
        // A host that doesn't take this device's input is sent none.
        try await withLink { desk in
            var reply = Self.reply
            reply[2] = 2
            let playing = try await play(desk, reply: reply)
            #expect(!playing.session.send(press))
            playing.session.stop()
            #expect(await desk.peer.next()?.kind == 0x7F)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func inputStaysOrderedAroundADisplayChange(allowed: Bool) async throws {
        let press = try InputMessage.press(0x04, modifiers: .shift)
        try await withLink { desk in
            var reply = Self.reply
            if !allowed { reply[2] = 2 }
            let playing = try await play(desk, reply: reply)
            let session = playing.session, link = session.mediaLink
            let choose = Data([1, 12, 2, 0, 0, 0, 1]), ack = Data([1, 14, 2, 0, 0, 0, 1])
            #expect(session.send(press) == allowed)
            link.pauseInput(true)
            #expect(link.send(choose))
            #expect(!session.send(press))
            #expect(link.send(ack))
            link.pauseInput(false)
            #expect(session.send(press) == allowed)
            let expected = allowed ? press.map { Message(kind: 0x10, payload: $0.bytes) } : []
            for next in expected + [Message(kind: 0x20, payload: choose), Message(kind: 0x20, payload: ack)] + expected {
                #expect(await desk.peer.next() == next)
            }
            session.stop()
            #expect(await desk.peer.next()?.kind == 0x7F)
            link.pauseInput(false)
            #expect(!session.send(press))
        }
    }

    @Test(.timeLimit(.minutes(1))) func opensTheSpareStreamOnce() async throws {
        try await withLink { desk in
            let session = try await launch(desk)
            let stream = try await session.openStream(on: DispatchQueue(label: "sharing"))
            stream.send(content: Data([1]), completion: .idempotent)
            var streams = desk.host.streams.makeAsyncIterator()
            #expect(await streams.next() != nil)
            await #expect(throws: DirectConnectionError.linkFailed) {
                try await session.openStream(on: DispatchQueue(label: "again"))
            }
            let cancelled = Task { () -> DirectConnectionError? in
                withUnsafeCurrentTask { $0?.cancel() }
                do throws(DirectConnectionError) { _ = try await session.openStream(on: .main) } catch { return error }
                return nil
            }
            #expect(await cancelled.value == .cancelled)
        }
    }

    // MARK: Pings

    @Test(.timeLimit(.minutes(1))) func answersPingsAndSendsItsOwn() async throws {
        try await withLink { desk in
            var timing = Self.patient
            timing.ping = .milliseconds(50)
            let playing = try await play(desk, timing: timing)
            desk.peer.send(0x30, Data([1, 2, 3, 4, 5, 6, 7, 8]))
            #expect(await desk.peer.next() == Message(kind: 0x31, payload: Data([1, 2, 3, 4, 5, 6, 7, 8])))
            // Each of its own has another number.
            var numbers: Set<Data> = []
            for _ in 0..<3 {
                let ping = try #require(await desk.peer.nextOfAny())
                #expect(ping.kind == 0x30 && ping.payload.count == 8 && numbers.insert(ping.payload).inserted)
            }
            playing.session.stop()
        }
    }

    @Test(.timeLimit(.minutes(1))) func endsWhenTheHostFallsSilent() async throws {
        try await withLink { desk in
            var timing = Self.patient
            // The launch has to come before the silence, on a busy machine too.
            (timing.ping, timing.silence) = (.milliseconds(100), .seconds(3))
            let playing = try await play(desk, timing: timing)
            #expect(await desk.peer.next(answering: false) == Message(kind: 0x7F, payload: Data([7])))
            #expect(await playing.ending() == .timedOut)
            #expect(await desk.peer.next() == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func lastsWhileTheHostAnswersPings() async throws {
        try await withLink { desk in
            var timing = Self.patient
            (timing.ping, timing.silence) = (.milliseconds(100), .seconds(3))
            let playing = try await play(desk, timing: timing)
            // Longer than the silence that would end it.
            for _ in 0..<35 {
                let ping = try #require(await desk.peer.nextOfAny())
                #expect(ping.kind == 0x30)
                desk.peer.send(0x31, ping.payload)
            }
            desk.peer.send(0x7F, Data([2]))
            #expect(await playing.ending() == .endedByHost)
        }
    }

    // MARK: Endings

    @Test(.timeLimit(.minutes(1)), arguments: EndReason.allCases)
    func saysWhyTheHostEnded(_ reason: EndReason) async throws {
        try await withLink { desk in
            let playing = try await play(desk)
            desk.peer.send(0x7F, Data([reason.rawValue]))
            // The host has said why, so it isn't told.
            #expect(await desk.peer.next() == nil)
            #expect(await playing.reasons() == [reason])
            #expect(playing.media.calls == [.start, .stop])
            #expect(try !playing.session.send([.key(0x04, pressed: true)]))
            await #expect(throws: LaunchError.ended(reason)) {
                try await playing.session.play(SyntheticMedia()) { _ in }
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func endsWhenTheConnectionIsLost() async throws {
        try await withLink { desk in
            let playing = try await play(desk)
            desk.peer.close()
            #expect(await playing.ending() == .disconnected)
        }
    }

    /// The stream ends in a header, after it, in its payload, and after a
    /// whole message, while the connection stays open.
    @Test(.timeLimit(.minutes(1)), arguments: [
        Data([0x20, 0]), Data([0x20, 0, 0, 2]), Data([0x20, 0, 0, 2, 7]), Data([0x20, 0, 0, 2, 7, 8]),
    ]) func endsAtOnceWhenTheHostEndsTheStream(_ last: Data) async throws {
        try await withLink { desk in
            let playing = try await play(desk)
            desk.peer.finish(last)
            #expect(await playing.ending() == .disconnected)
            #expect(playing.media.calls == [.start] + (last.count == 6 ? [.receive(Data([7, 8]))] : []) + [.stop])
        }
    }

    /// An unknown kind, a length its kind can't have, a kind only a client
    /// sends, a second reply, a refusal after the reply, and an unknown end.
    @Test(.timeLimit(.minutes(1)), arguments: [
        Data([0x05, 0, 0, 1, 0]), Data([0x20, 0, 4, 1]), Data([0x10, 0, 0, 1, 0]), Data([0x02, 0, 0, 18]) + reply,
        Data([0x03, 0, 0, 1, 3]), Data([0x7F, 0, 0, 1, 9]),
    ]) func endsWhenTheHostBreaksTheProtocol(_ bytes: Data) async throws {
        try await withLink { desk in
            let playing = try await play(desk)
            desk.peer.send(bytes)
            #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([6])))
            #expect(await desk.peer.next() == nil)
            #expect(await playing.reasons() == [.protocolError])
            #expect(playing.media.calls == [.start, .stop])
        }
    }

    @Test(.timeLimit(.minutes(1))) func stoppingTellsTheHostAndNoOneElse() async throws {
        try await withLink { desk in
            let playing = try await play(desk)
            playing.session.stop()
            playing.session.stop()
            // Nothing follows the ending.
            #expect(playing.session.mediaLink.send(Data([1])))
            #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([1])))
            #expect(await desk.peer.next() == nil)
            #expect(playing.media.calls == [.start, .stop])
            #expect(await playing.reasons().isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1))) func lettingGoOfTheSessionStopsIt() async throws {
        try await withLink { desk in
            var session: DirectSession? = try await launch(desk)
            let media = SyntheticMedia(), (endings, end) = AsyncStream.makeStream(of: EndReason.self)
            try await session?.play(media) { end.yield($0) }
            #expect(await desk.peer.next()?.kind == 0x04)
            session = nil
            #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([1])))
            #expect(await desk.peer.next() == nil)
            #expect(media.calls == [.start, .stop])
            end.finish()
            #expect(await endings.first { _ in true } == nil)
        }
    }

    @Test(.timeLimit(.minutes(1))) func endsWhenItsMediaFails() async throws {
        try await withLink { desk in
            let playing = try await play(desk)
            playing.session.mediaLink.fail()
            #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([5])))
            #expect(await playing.ending() == .mediaFailed)
        }
        // Silent for longer than a working link ever is: the link was lost.
        try await withLink { desk in
            var timing = Self.patient
            timing.lost = .zero
            let playing = try await play(desk, timing: timing)
            playing.session.mediaLink.fail()
            #expect(await desk.peer.next() == Message(kind: 0x7F, payload: Data([7])))
            #expect(await playing.ending() == .timedOut)
        }
        // The host's own reason, if it comes in time, is the one given.
        try await withLink { desk in
            var timing = Self.patient
            timing.grace = Self.never
            let playing = try await play(desk, timing: timing)
            playing.session.mediaLink.fail()
            desk.peer.send(0x7F, Data([3]))
            #expect(await playing.ending() == .revoked)
        }
    }

    @Test(.timeLimit(.minutes(1))) func endsWhenTheHostStopsReading() async throws {
        try await withLink { desk in
            let playing = try await play(desk), link = playing.session.mediaLink
            // Far more than the connection and the session together hold.
            for _ in 0..<16_384 { link.send(Data(repeating: 1, count: 1024)) }
            #expect(await playing.ending() == .timedOut)
        }
    }

    @Test func waitsAsLongAsTheHostExpects() {
        let timing = SessionTiming()
        #expect(timing.launch == .seconds(10) && timing.ping == .seconds(2) && timing.silence == .seconds(10))
        #expect(timing.lost == .seconds(4) && timing.grace == .milliseconds(300))
    }
}
