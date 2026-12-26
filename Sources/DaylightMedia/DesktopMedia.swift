import DaylightDirect
import Foundation
import os

/// The pictures and sound of a desktop that is playing, and where the Mac's
/// pointer is in them.
///
/// ``play(_:ended:)`` makes one. It keeps the newest picture, so that
/// whatever shows the desktop has a picture at once, whenever it begins.
/// Letting go of it doesn't end the desktop: the session does that.
public final class DesktopMedia: Sendable {
    /// The Mac's sound, which plays only once started. Nil if the Mac sends
    /// none, because the launch didn't ask for it or the Mac's settings
    /// don't allow it.
    public let sound: MacSound?
    private let pictures: Pictures
    private let receiver: MediaReceiver

    private init(_ pictures: Pictures, _ sound: MacSound?, _ receiver: MediaReceiver) {
        self.pictures = pictures
        self.sound = sound
        self.receiver = receiver
    }

    /// Plays a launched desktop: asks the Mac for its pictures and decodes
    /// them. Returns once the first picture has been decoded, which is when
    /// there is a desktop to show.
    ///
    /// Throws `.ended` if the desktop ends before that, and `.cancelled` if
    /// the task is cancelled before that, which ends the desktop. Nothing is
    /// left running after either. It has no time limit of its own, but a
    /// desktop whose first picture hasn't come after ten seconds ends.
    ///
    /// `ended` is called once if the desktop ends after its first picture,
    /// other than by ``DirectSession/stop()`` or by letting go of the
    /// session. It is never called if this throws. It may be called before
    /// the caller has this call's result. It is called on the connection's
    /// queue: don't wait there for another queue.
    public static func play(_ session: DirectSession,
                            ended: @escaping @Sendable (EndReason) -> Void) async throws(LaunchError) -> DesktopMedia {
        try await play(session, localCursor: false, ended: ended)
    }

    /// As ``play(_:ended:)``, optionally drawing the cursor on this device.
    /// When requested, install ``followCursor(_:)`` before showing the first
    /// picture. Draw a cursor only after a report arrives. Older hosts and
    /// view-only sessions continue to include it in their pictures.
    public static func play(_ session: DirectSession, localCursor: Bool,
                            ended: @escaping @Sendable (EndReason) -> Void) async throws(LaunchError) -> DesktopMedia {
        try await play(session, decoder: nil, output: EngineSoundOutput(), timing: MediaReceiver.Timing(),
                       localCursor: localCursor && session.reply.inputAllowed, ended: ended)
    }

    static func play(_ session: some PlayableSession, decoder: (any PictureDecoder)?, output: any SoundOutput,
                     timing: MediaReceiver.Timing, localCursor: Bool = false,
                     ended: @escaping @Sendable (EndReason) -> Void) async throws(LaunchError) -> DesktopMedia {
        let pictures = Pictures()
        let beginning = Beginning(ended)
        let sound = session.hasSound ? MacSound(output: output, now: timing.now) : nil
        let receiver = MediaReceiver(codec: session.codec, over: session.transport, decoder: decoder, sound: sound,
                                     timing: timing, localCursor: localCursor) { picture in
            pictures.take(picture)
            beginning.pictureCame()
        }
        try await session.play(receiver) { beginning.desktopEnded($0) }
        let failure = await withTaskCancellationHandler {
            await beginning.outcome()
        } onCancel: {
            beginning.cancel()
        }
        if let failure {
            // Only a cancelled desktop is still going.
            session.stop()
            throw failure
        }
        return DesktopMedia(pictures, sound, receiver)
    }

    /// Gives `show` the newest picture at once, and then each later one as
    /// it is decoded, in order and one at a time. It takes the place of the
    /// `show` given before, which isn't called again once this returns. Nil
    /// only stops the one before.
    ///
    /// `show` is called on the thread that calls this, and after that on
    /// the queue that decodes pictures, which it shouldn't keep long. Once
    /// the desktop has ended no more pictures come, and the newest stays.
    public func show(_ show: (@Sendable (DecodedPicture) -> Void)?) {
        pictures.show(show)
    }

    /// Ask the host once for its display list. A host without this feature
    /// never answers. Show a picker only when there are multiple options.
    ///
    /// A cached answer and changes made by ``chooseDisplay(_:)`` are passed
    /// on synchronously. Other updates arrive on the connection or decoder
    /// queue, one at a time. Never wait for another queue in the callback.
    /// Nil removes the listener without interrupting an ongoing change.
    public func followDisplays(_ take: (@Sendable (DesktopDisplays) -> Void)?) {
        receiver.displays.follow(take)
    }

    /// Returns true if the request was sent. Only one switch can be in
    /// progress. Input resumes after the new display has a decoded picture,
    /// or the Mac confirms it is still sending the original display.
    @discardableResult
    public func chooseDisplay(_ id: UInt8) -> Bool {
        receiver.displays.choose(id)
    }

    /// Gives the newest cursor immediately on the caller's thread, then
    /// each update on the connection queue. Nil detaches the listener, but
    /// never switches capture mode mid-session. The latest report remains
    /// available to the next listener until the session ends.
    public func followCursor(_ take: (@Sendable (DesktopCursor) -> Void)?) {
        receiver.followCursor(take)
    }

    /// Asks the Mac to say where its pointer is, and gives `take` each place
    /// it says: the first at once, and another whenever the pointer has
    /// moved, up to 60 a second. It takes the place of the `take` given
    /// before, which isn't called again once this returns. Nil only stops
    /// the one before, and has the Mac stop.
    ///
    /// A Mac whose Daylight doesn't know how never answers, so `take` isn't
    /// called. Nor is it once the desktop has ended.
    ///
    /// A cached local cursor is replayed on the caller's thread. Otherwise
    /// `take` is called on the connection's queue, one place at a time and in
    /// order: don't wait there for another thread. Only the newest place is
    /// where the pointer is, so let it replace one that hasn't been used.
    public func followPointer(_ take: (@Sendable (PointerPlace) -> Void)?) {
        receiver.followPointer(take)
    }
}

/// A launched desktop, as playing it needs one: a ``DirectSession``, or a
/// stand-in for it in tests.
protocol PlayableSession: Sendable {
    /// The codec of the pictures the Mac sends.
    var codec: VideoCodec { get }
    /// Whether the Mac sends its sound too.
    var hasSound: Bool { get }
    /// Carries the desktop's media.
    var transport: any MediaTransport { get }
    /// As ``DirectSession/play(_:ended:)``.
    func play(_ media: any SessionMedia, ended: @escaping @Sendable (EndReason) -> Void) async throws(LaunchError)
    /// As ``DirectSession/stop()``.
    func stop()
}

extension DirectSession: PlayableSession {
    var codec: VideoCodec { reply.codec }
    var hasSound: Bool { reply.audio }
    var transport: any MediaTransport { mediaLink }
}

/// The newest picture of a desktop, and what is shown each one.
private final class Pictures: @unchecked Sendable {
    /// Held while a picture is handed over, so that they are handed over one
    /// at a time and in order. `show` may change what is shown from inside
    /// itself.
    private let turn = NSRecursiveLock()
    private var newest: DecodedPicture?
    private var show: (@Sendable (DecodedPicture) -> Void)?

    func take(_ picture: DecodedPicture) {
        turn.withLock {
            newest = picture
            show?(picture)
        }
    }

    func show(_ show: (@Sendable (DecodedPicture) -> Void)?) {
        turn.withLock {
            self.show = show
            if let newest { show?(newest) }
        }
    }
}

/// Whether a desktop got as far as its first picture, and who hears how it
/// ends: the call that plays it until then, and `ended` after.
private final class Beginning: Sendable {
    private enum Phase {
        /// No picture yet. The call that plays the desktop waits, once it
        /// has got that far.
        case waiting(CheckedContinuation<LaunchError?, Never>?)
        case playing
        case failed(LaunchError)
    }

    private let phase = OSAllocatedUnfairLock(uncheckedState: Phase.waiting(nil))
    private let ended: @Sendable (EndReason) -> Void

    init(_ ended: @escaping @Sendable (EndReason) -> Void) {
        self.ended = ended
    }

    /// Nil once the first picture has been decoded, or why none will be.
    func outcome() async -> LaunchError? {
        await withCheckedContinuation { waiting in
            let decided: LaunchError?? = phase.withLockUnchecked { phase in
                switch phase {
                case .waiting:
                    phase = .waiting(waiting)
                    return nil
                case .playing: return .some(nil)
                case .failed(let failure): return failure
                }
            }
            if let decided { waiting.resume(returning: decided) }
        }
    }

    func pictureCame() {
        settle(.playing, telling: nil)
    }

    func cancel() {
        settle(.failed(.cancelled), telling: .cancelled)
    }

    func desktopEnded(_ reason: EndReason) {
        if !settle(.failed(.ended(reason)), telling: .ended(reason)) { ended(reason) }
    }

    /// Returns false if the first picture had already come.
    @discardableResult
    private func settle(_ settled: Phase, telling outcome: LaunchError?) -> Bool {
        let (waiting, wasPlaying) = phase.withLockUnchecked { phase -> (CheckedContinuation<LaunchError?, Never>?, Bool) in
            switch phase {
            case .waiting(let waiting):
                phase = settled
                return (waiting, false)
            case .playing: return (nil, true)
            case .failed: return (nil, false)
            }
        }
        waiting?.resume(returning: outcome)
        return !wasPlaying
    }
}
