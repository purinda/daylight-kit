import DaylightInput
import Foundation
import Network
import os

/// Why a Mac did not start a desktop.
public enum LaunchError: Error, Equatable, Sendable {
    /// The Mac declined it.
    case refused(LaunchRefusal)
    /// The connection ended first.
    case ended(EndReason)
    /// The task was cancelled.
    case cancelled
}

/// The standard folder where this client saves incoming files. The Mac
/// can show the sender how to find it after a successful transfer.
public enum FileDestination: UInt8, Sendable, Hashable {
    /// Finder → Downloads → Daylight.
    case macDownloads = 1
    /// Files → On My iPhone → Daylight → Received.
    case iPhoneReceived = 2
    /// Files → On My iPad → Daylight → Received.
    case iPadReceived = 3

    /// Version 1, media kind 15, then the folder code. Never send a path.
    fileprivate var message: Data { Data([1, 15, rawValue]) }
}

/// One desktop of a paired Mac, over a direct connection.
///
/// It lasts until either end ends it, or its owner lets go of it, which ends
/// it as ``stop()`` does. The connection ends with it: another desktop needs
/// another connection.
public final class DirectSession: Sendable {
    /// The desktop that the Mac sends.
    public let reply: LaunchReply
    /// What this device and the Mac both allow to be shared.
    public let sharing: SharingDirections
    private let core: SessionCore
    private let fileDestination: FileDestination?

    private init(_ core: SessionCore, _ request: LaunchRequest, _ reply: LaunchReply,
                 fileDestination: FileDestination?) {
        self.core = core
        self.reply = reply
        sharing = request.sharing.agreed(withHost: reply.sharing)
        self.fileDestination = sharing.contains(.receiveFiles) ? fileDestination : nil
    }

    deinit { core.stop(origin: .clientRelease) }

    /// Asks the Mac at the other end of `link` for the desktop that `request`
    /// describes. Returns once the Mac has committed to it. The Mac shows
    /// nothing until the media code plays the session, and ends one that
    /// isn't played within twenty seconds.
    ///
    /// Give each launch a link of its own, just opened: the Mac closes one
    /// that asks for nothing within ten seconds. A launch that fails closes
    /// it.
    public static func launch(_ request: LaunchRequest,
                              over link: DirectLink) async throws(LaunchError) -> DirectSession {
        try await launch(request, over: link, fileDestination: nil)
    }

    /// Asks for a desktop as in ``launch(_:over:)``. If both ends permit
    /// files from the Mac, tell it which folder this client uses when
    /// playback starts. Omit the hint for a custom destination.
    public static func launch(_ request: LaunchRequest, over link: DirectLink,
                              fileDestination: FileDestination?) async throws(LaunchError) -> DirectSession {
        try await launch(request, over: link, fileDestination: fileDestination, timing: SessionTiming())
    }

    static func launch(_ request: LaunchRequest, over link: DirectLink,
                       fileDestination: FileDestination? = nil,
                       timing: SessionTiming) async throws(LaunchError) -> DirectSession {
        let core = SessionCore(link, timing)
        return DirectSession(core, request, try await core.launch(request), fileDestination: fileDestination)
    }

    /// Sends pointer and key messages to the Mac, in order. Returns false,
    /// having sent none, if the Mac doesn't take input from this device or
    /// the desktop isn't playing or is changing displays. The Mac drops
    /// what comes before its first picture.
    @discardableResult
    public func send(_ input: [InputMessage]) -> Bool {
        core.send(input)
    }

    /// Ends the desktop. The Mac hears of it, and `ended` is not called.
    public func stop() {
        core.stop()
    }

    /// Starts `media`, then asks the Mac for pictures and sound. Only the
    /// first call does anything. Throws if the desktop has already ended.
    ///
    /// `ended` is called once, on the link's queue, if the desktop ends other
    /// than by ``stop()`` or by letting go of the session. `media` has been
    /// stopped by then. Don't wait there for another queue.
    package func play(_ media: any SessionMedia,
                      ended: @escaping @Sendable (EndReason) -> Void) async throws(LaunchError) {
        try await core.play(media, fileDestination: fileDestination, ended)
    }

    /// Carries this session's media.
    package var mediaLink: MediaLink { MediaLink(core: core) }

    /// A sharing attempt can be retried only while no stream was created.
    package var canOpenStream: Bool { core.link.canOpenStream }

    /// Opens the connection's spare stream for sharing, and starts it on
    /// `queue`. A session has one, and this opens it once. It ends with the
    /// session.
    package func openStream(on queue: DispatchQueue) async throws(DirectConnectionError) -> NWConnection {
        do throws(LinkOpening.Failure) { return try await core.link.openStream(on: queue) } catch {
            throw error == .cancelled ? .cancelled : .linkFailed
        }
    }
}

/// What turns a session's datagrams and media messages into pictures and
/// sound. The session reads neither. It calls these on the link's queue, one
/// at a time, so none may wait.
package protocol SessionMedia: AnyObject, Sendable {
    /// Optional request to omit the cursor from capture. The choice must
    /// be sent on this same ordered stream immediately before play.
    var cursorRequest: Data? { get }
    /// Begins asking for datagrams, before the Mac is told to send any.
    func start()
    /// Takes a media message from the Mac, 1 to 1024 bytes.
    func receive(_ message: Data)
    /// The desktop has ended. Nothing is called after this.
    func stop()
}

/// How the media of one session reaches the Mac and hears from it.
package struct MediaLink: Sendable {
    fileprivate let core: SessionCore

    /// Passes on the next datagram, 1 to 1152 bytes, or nil once the session
    /// has ended. Ask again for the one after it.
    package func receiveDatagram(_ completion: @escaping @Sendable (Data?) -> Void) {
        core.link.receiveDatagram(completion)
    }

    /// Sends the Mac a media message. Returns false, having sent nothing,
    /// unless it is 1 to 1024 bytes.
    @discardableResult
    package func send(_ message: Data) -> Bool {
        guard (1...ControlFrame.longestMedia).contains(message.count) else { return false }
        core.send(media: message)
        return true
    }

    /// Suspend new input during display changes. Resuming never changes
    /// the host's input permission.
    package func pauseInput(_ paused: Bool) {
        core.pauseInput(paused)
    }

    /// Ends the desktop because its media can't go on.
    package func fail() {
        core.mediaFailed()
    }
}

/// How long a session waits for each thing. Only tests choose others.
struct SessionTiming: Sendable {
    /// For the Mac to answer a launch.
    var launch: Duration = .seconds(10)
    /// Between pings.
    var ping: Duration = .seconds(2)
    /// For the Mac to say anything.
    var silence: Duration = .seconds(10)
    /// Media that fails after the Mac has been silent this long failed
    /// because the connection was lost.
    var lost: Duration = .seconds(4)
    /// For an ending to reach the other end before the link closes, and for
    /// the Mac to explain why its media stopped.
    var grace: Duration = .milliseconds(300)
}

/// A session's workings, apart from the ``DirectSession`` that its owner
/// holds, so that letting go of that ends it.
private final class SessionCore: @unchecked Sendable {
    private enum Phase { case new, launching, launched, playing, ended(EndReason) }
    typealias Launched = Result<LaunchReply, LaunchError>

    let link: DirectLink
    private let timing: SessionTiming
    private let queue: DispatchQueue
    /// Switching screens may suspend input but never grant it.
    private let inputState = OSAllocatedUnfairLock(initialState: (allowed: false, paused: false))
    // Everything below belongs to `queue`, the link's own.
    private let channel: ControlChannel
    private var phase = Phase.new
    #if DAYLIGHT_SESSION_DIAGNOSTICS
    private let attemptID = SessionLog.attemptID
    private var playbackStarted: ContinuousClock.Instant?
    #endif
    private var launching: (request: LaunchRequest, continuation: CheckedContinuation<Launched, Never>)?
    private var inputAllowed = false
    private var media: (any SessionMedia)?
    private var ended: (@Sendable (EndReason) -> Void)?

    init(_ link: DirectLink, _ timing: SessionTiming) {
        self.link = link
        self.timing = timing
        queue = link.queue
        channel = ControlChannel(link.control, on: link.queue)
    }

    // MARK: Calls from any thread

    func launch(_ request: LaunchRequest) async throws(LaunchError) -> LaunchReply {
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in queue.async { self.begin(request, continuation) } }
        } onCancel: {
            queue.async { self.abandon() }
        }
        return try outcome.get()
    }

    func play(_ media: any SessionMedia, fileDestination: FileDestination?,
              _ ended: @escaping @Sendable (EndReason) -> Void) async throws(LaunchError) {
        let outcome: Result<Void, LaunchError> = await withCheckedContinuation { continuation in
            queue.async {
                if case .ended(let reason) = self.phase {
                    return continuation.resume(returning: .failure(.ended(reason)))
                }
                self.begin(media, fileDestination: fileDestination, ended)
                continuation.resume(returning: .success(()))
            }
        }
        return try outcome.get()
    }

    func send(_ input: [InputMessage]) -> Bool {
        // Admit and enqueue under the same lock. A choice on another
        // thread must never overtake input for the previous display.
        inputState.withLock { state in
            guard state.allowed && !state.paused else { return false }
            queue.async { input.forEach { self.channel.send(.input($0)) } }
            return true
        }
    }

    func pauseInput(_ paused: Bool) {
        inputState.withLock { $0.paused = paused }
    }

    func send(media message: Data) {
        queue.async { self.channel.send(.media(message)) }
    }

    func stop(origin: SessionEndOrigin = .clientStop) {
        queue.async {
            self.ended = nil
            self.end(.disconnected, telling: true, origin: origin)
        }
    }

    /// The media often stops first when the connection is lost or the Mac
    /// ends the desktop. The control stream then knows the reason, or soon
    /// will.
    func mediaFailed() {
        queue.async { [self] in
            guard case .playing = phase else { return }
            guard channel.silence < timing.lost else { return end(.timedOut, telling: true, origin: .media) }
            queue.after(timing.grace) { self.end(.mediaFailed, telling: true, origin: .media) }
        }
    }

    // MARK: On the queue

    private func begin(_ request: LaunchRequest, _ continuation: CheckedContinuation<Launched, Never>) {
        guard case .new = phase else { return continuation.resume(returning: .failure(.cancelled)) }
        phase = .launching
        launching = (request, continuation)
        channel.start(ping: timing.ping, silence: timing.silence) { [weak self] in self?.receive($0) }
        channel.send(.launch(request))
        queue.after(timing.launch) { [weak self] in
            guard let self, case .launching = phase else { return }
            end(.timedOut, telling: true)
        }
    }

    /// The launch was cancelled, perhaps before it began.
    private func abandon() {
        switch phase {
        case .new, .launching: end(.disconnected, telling: true, as: .cancelled)
        case .launched, .playing, .ended: break
        }
    }

    private func begin(_ media: any SessionMedia, fileDestination: FileDestination?,
                       _ ended: @escaping @Sendable (EndReason) -> Void) {
        guard case .launched = phase else { return }
        phase = .playing
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        playbackStarted = .now
        #if targetEnvironment(simulator) || os(macOS)
        channel.startClientQUIC()
        #endif
        #endif
        self.media = media
        self.ended = ended
        media.start()
        if inputAllowed, let request = media.cursorRequest, (1...ControlFrame.longestMedia).contains(request.count) {
            channel.send(.media(request))
        }
        channel.send(.play)
        // Older hosts ignore unknown media kinds only after play.
        if let fileDestination { channel.send(.media(fileDestination.message)) }
        inputState.withLock { $0.allowed = inputAllowed }
    }

    private func receive(_ result: Result<HostMessage, ControlChannel.Failure>) {
        switch (result, phase) {
        case (.success(.launched(let reply)), .launching):
            guard let launching, reply.answers(launching.request) else { return end(.protocolError, telling: true) }
            phase = .launched
            inputAllowed = reply.inputAllowed
            self.launching = nil
            launching.continuation.resume(returning: .success(reply))
        case (.success(.refused(let refusal)), .launching):
            end(.disconnected, telling: false, as: .refused(refusal))
        case (.success(.media(let message)), .playing): media?.receive(message)
        // Nothing takes it before the desktop plays.
        case (.success(.media), .launched): break
        case (.success(.end(let reason)), _): end(reason, telling: false, origin: .host)
        case (.success, _), (.failure(.malformed), _): end(.protocolError, telling: true, origin: .protocolError)
        case (.failure(.silent), _): end(.timedOut, telling: true, origin: .controlTimeout)
        case (.failure(.backlog), _): end(.timedOut, telling: true, origin: .controlBacklog)
        case (.failure(.closed), _): end(.disconnected, telling: false, origin: .controlClosed)
        }
    }

    /// Ends the desktop, once, `telling` the Mac why unless it said so
    /// itself. A launch still waiting fails, `as` told or for the same
    /// reason.
    private func end(_ reason: EndReason, telling: Bool, origin: SessionEndOrigin = .clientStop,
                     as failure: LaunchError? = nil) {
        if case .ended = phase { return }
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        if let playbackStarted {
            let now = ContinuousClock.now
            let endedAt = Date()
            #if targetEnvironment(simulator) || os(macOS)
            let uptime = channel.clientQUIC.map { _ in Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }
            #endif
            var event = SessionDiagnosticEvent(
                endedAt: endedAt, durationMs: milliseconds(playbackStarted.duration(to: now)),
                reason: String(describing: reason), origin: origin,
                controlSilenceMs: milliseconds(channel.silence), controlError: channel.readError,
                media: (media as? any DiagnosedMedia)?.diagnostics.summary(at: now),
                attemptID: attemptID, endedAtMs: Int64(endedAt.timeIntervalSince1970 * 1000)
            )
            event.controlWrites = channel.controlWrites?.summary(at: now)
            #if targetEnvironment(simulator) || os(macOS)
            event.clientEndUptimeMs = uptime
            event.clientQUIC = channel.clientQUIC?.history.summary(at: now)
            event.clientQUICTruncated = channel.clientQUIC?.history.truncated
            #endif
            SessionLog.record(event)
        }
        #endif
        phase = .ended(reason)
        inputState.withLock { $0.allowed = false }
        media?.stop()
        media = nil
        if telling { channel.send(.end(reason)) }
        channel.close()
        if telling { queue.after(timing.grace) { [link] in link.close() } } else { link.close() }
        launching?.continuation.resume(returning: .failure(failure ?? .ended(reason)))
        launching = nil
        let ended = self.ended
        self.ended = nil
        ended?(reason)
    }
}

extension LaunchReply {
    /// Whether a host could answer `request` with this. It sends exactly the
    /// size and rate asked for, or refuses. It uses HEVC, sends sound and
    /// goes up to a bitrate only as this device allowed.
    func answers(_ request: LaunchRequest) -> Bool {
        width == request.width && height == request.height && frameRate == request.frameRate
            && (codec == .h264 || request.allowsHEVC) && (!audio || request.audio)
            && maximumBitrate <= request.maximumBitrate
    }
}
