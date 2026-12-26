import DaylightDirect
import Foundation
import os
@testable import DaylightMedia

/// Stands in for a launched desktop. It plays, stops and ends as a
/// ``DirectSession`` says it does, with a made-up Mac at the other end.
final class SyntheticSession: PlayableSession {
    /// The session's link: a failure of the media ends the desktop.
    private struct Link: MediaTransport {
        let session: SyntheticSession

        func receiveDatagram(_ completion: @escaping @Sendable (Data?) -> Void) {
            session.link.receiveDatagram(completion)
        }

        func send(_ message: Data) -> Bool { session.link.send(message) }

        func pauseInput(_ paused: Bool) { session.link.pauseInput(paused) }

        func fail() {
            session.link.fail()
            session.end(.mediaFailed)
        }
    }

    private struct State {
        var media: (any SessionMedia)?
        var ended: (@Sendable (EndReason) -> Void)?
        var reason: EndReason?
        var plays = 0
        var stops = 0
    }

    let codec = VideoCodec.h264
    let hasSound: Bool
    /// What the Mac sends and hears.
    let link = SyntheticTransport()
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    /// Each time the desktop began to play.
    let playing: AsyncStream<Void>
    private let played: AsyncStream<Void>.Continuation

    init(hasSound: Bool = false) {
        self.hasSound = hasSound
        (playing, played) = AsyncStream.makeStream()
    }

    var cursorRequest: Data? { state.withLockUnchecked { $0.media?.cursorRequest } }
    var transport: any MediaTransport { Link(session: self) }

    func play(_ media: any SessionMedia, ended: @escaping @Sendable (EndReason) -> Void) async throws(LaunchError) {
        let reason = state.withLockUnchecked { state -> EndReason? in
            guard state.reason == nil else { return state.reason }
            state.media = media
            state.ended = ended
            state.plays += 1
            return nil
        }
        if let reason { throw .ended(reason) }
        media.start()
        played.yield()
    }

    func stop() {
        let media = state.withLockUnchecked { state -> (any SessionMedia)? in
            state.stops += 1
            guard state.reason == nil else { return nil }
            state.reason = .disconnected
            state.ended = nil
            defer { state.media = nil }
            return state.media
        }
        media?.stop()
    }

    /// The desktop ends, as when the Mac ends it or the connection is lost.
    func end(_ reason: EndReason) {
        let (media, ended) = state.withLockUnchecked { state -> ((any SessionMedia)?, (@Sendable (EndReason) -> Void)?) in
            guard state.reason == nil else { return (nil, nil) }
            state.reason = reason
            defer { (state.media, state.ended) = (nil, nil) }
            return (state.media, state.ended)
        }
        media?.stop()
        ended?(reason)
    }

    /// The Mac says something about the media on the control stream. Like
    /// the session, this passes nothing on once the desktop has ended.
    func say(_ message: Data) {
        state.withLockUnchecked(\.media)?.receive(message)
    }

    /// How many times it was asked to play, having not yet ended.
    var plays: Int { state.withLockUnchecked(\.plays) }
    /// How many times it was stopped from this end.
    var stops: Int { state.withLockUnchecked(\.stops) }
    /// Why it ended, once it has.
    var reason: EndReason? { state.withLockUnchecked(\.reason) }
}
