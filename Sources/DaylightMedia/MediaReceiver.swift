import DaylightDirect
import DaylightWire
import Foundation
import os

/// How a session's media reaches this device, and how this device answers
/// for it: a session's ``MediaLink``, or a stand-in for it in tests.
protocol MediaTransport: Sendable {
    /// Passes on the next datagram, or nil once there are no more.
    func receiveDatagram(_ completion: @escaping @Sendable (Data?) -> Void)
    /// Sends the Mac a message about the media, 1 to 1024 bytes.
    @discardableResult
    func send(_ message: Data) -> Bool
    /// Gate input while the desktop changes screens.
    func pauseInput(_ paused: Bool)
    /// Ends the desktop because its media can't go on.
    func fail()
}

extension MediaLink: MediaTransport {}

/// Turns a session's datagrams into pictures that can be shown.
///
/// It puts the pictures together on a queue of its own, asking for a
/// datagram only once it has dealt with the last, because the session's
/// queue must never wait. The pictures are decoded on another, so that
/// neither waits for the decoder. When the pictures stop, it asks the Mac
/// for a keyframe, and in the end gives the desktop up: see
/// ``VideoRecovery``. Every tenth of a second it tells the Mac what has
/// come and how the path is doing, which the Mac sets its bitrate by: see
/// ``PathMeasure``. The control stream carries pointer and display
/// updates alongside recovery settings. Sound goes to its own player,
/// which nothing here waits for, and which can't end the desktop.
final class MediaReceiver: SessionMedia, @unchecked Sendable {
    /// So many datagrams in a row that can't be read end the desktop.
    static let mostUnreadable = 256

    /// How long the receiver waits for each thing, and how it tells the
    /// time. Only tests choose others.
    struct Timing: Sendable {
        /// Between looks at how the media is doing, and between reports to
        /// the Mac.
        var check: Duration = .milliseconds(100)
        var video = VideoRecovery.Timing()
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
    }

    private struct Life {
        var stopped = false
        var checks: (any DispatchSourceTimer)?
    }

    private let link: any MediaTransport
    private let timing: Timing
    private let queue: DispatchQueue
    private let decoding: DecodingQueue
    private let sound: MacSound?
    private let recovery: VideoRecovery
    private let recoveryTiming: RecoveryTiming
    private let life: OSAllocatedUnfairLock<Life>
    private let pointer = PointerFollowing()
    let displays: DisplayFollowing
    let cursorRequest: Data?
    // The rest belongs to `queue`.
    private var pictures: PictureStream
    private var unreadable = 0
    /// The packets have made a whole picture.
    private var passedAny = false
    private var path: PathMeasure
    #if DAYLIGHT_SESSION_DIAGNOSTICS
    let diagnostics: MediaDiagnostics
    private var lastVideo: ContinuousClock.Instant?
    #endif

    /// `show` is given each picture in turn, on the queue that decodes
    /// them, and shouldn't keep it long. `decoder` is the system's unless a
    /// test gives another. `sound` is given the Mac's sound, if any comes,
    /// and ends with the desktop.
    init(codec: VideoCodec, over link: any MediaTransport, decoder: (any PictureDecoder)? = nil, sound: MacSound? = nil,
         timing: Timing = Timing(), localCursor: Bool = false, show: @escaping @Sendable (DecodedPicture) -> Void) {
        let queue = DispatchQueue(label: "app.daylight.kit.media", qos: .userInteractive)
        let life = OSAllocatedUnfairLock(uncheckedState: Life())
        let now = timing.now
        let displays = DisplayFollowing(link: link, now: now)
        self.displays = displays
        let measured = RecoveryTiming()
        recoveryTiming = measured
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        let environment = ProcessInfo.processInfo.environment
        let fragments = RecoveryFragmentTrace.make(environment: environment)
        let diagnostics = MediaDiagnostics(traceKeyframes: environment["DAYLIGHT_BENCHMARK"] == "1",
                                           recoveryTrace: fragments)
        self.diagnostics = diagnostics
        #endif
        let recovery = VideoRecovery(timing: timing.video, at: now()) { [link] request in
            if case .keyframeRequest(let newest) = request {
                let time = now()
                measured.requested(newest, at: time)
                #if DAYLIGHT_SESSION_DIAGNOSTICS
                diagnostics.record(.request, picture: newest, at: time)
                #endif
            }
            link.send(request.bytes)
        }
        pictures = PictureStream(codec: codec)
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        pictures.fragmentTrace = fragments
        #endif
        path = PathMeasure(at: now())
        self.cursorRequest = localCursor ? MediaMessage.localCursor.bytes : nil
        self.link = link
        self.sound = sound
        self.timing = timing
        self.queue = queue
        self.life = life
        self.recovery = recovery
        decoding = DecodingQueue(decoder: decoder ?? HardwareDecoder(codec: codec), show: { picture in
            let report = measured.decoded(picture.number, now: now)
            show(picture)
            displays.decoded(picture.number)
            if let report, !life.withLockUnchecked(\.stopped) { link.send(report) }
        }) { number in
            queue.async {
                guard !life.withLockUnchecked(\.stopped) else { return }
                recovery.decodingHalted(at: number, now: now())
            }
        }
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        if diagnostics.traceKeyframes { decoding.traceKeyframes(in: diagnostics) }
        #endif
    }

    /// Only the first call does anything, and none does once stopped.
    func start() {
        let checks = life.withLockUnchecked { life -> (any DispatchSourceTimer)? in
            guard !life.stopped, life.checks == nil else { return nil }
            life.checks = DispatchSource.makeTimerSource(queue: queue)
            return life.checks
        }
        guard let checks else { return }
        checks.schedule(deadline: .now() + timing.check.interval, repeating: timing.check.interval,
                        leeway: .milliseconds(10))
        checks.setEventHandler { [weak self] in self?.check() }
        queue.async { [self, now = timing.now] in
            recovery.begin(at: now())
            path = PathMeasure(at: now())
        }
        checks.resume()
        receiveNext()
    }

    /// Unknown extensions and host bitrate notices are safe to ignore.
    func receive(_ message: Data) {
        if cursorRequest != nil, let cursor = DesktopCursor(message) {
            pointer.came(cursor)
        } else if let place = PointerPlace(message) {
            pointer.came(place)
        } else if let display = DisplayMessage(message) {
            displays.receive(display)
        } else {
            recoveryTiming.configure(message)
        }
    }

    func followCursor(_ take: (@Sendable (DesktopCursor) -> Void)?) {
        pointer.followCursor(take)
    }

    /// As ``DesktopMedia/followPointer(_:)``.
    func followPointer(_ take: (@Sendable (PointerPlace) -> Void)?) {
        pointer.follow(take, asking: link)
    }

    /// No picture is given out after this, except one already on its way.
    /// It waits for neither the decoder nor the sound.
    func stop() {
        let checks = life.withLockUnchecked { life in
            life.stopped = true
            defer { life.checks = nil }
            return life.checks
        }
        checks?.cancel()
        decoding.stop()
        sound?.end()
        displays.stop()
        pointer.stop()
    }

    private var isStopped: Bool { life.withLockUnchecked(\.stopped) }

    private func receiveNext() {
        link.receiveDatagram { [weak self] datagram in
            guard let self else { return }
            queue.async { self.take(datagram) }
        }
    }

    private func take(_ datagram: Data?) {
        guard !isStopped else { return }
        guard let datagram else { return fail(.datagramClosed) }
        guard read(datagram) else { return fail(.unreadableDatagrams) }
        receiveNext()
    }

    private func fail(_ cause: MediaEndCause) {
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        diagnostics.failed(cause)
        #endif
        stop()
        link.fail()
    }

    /// Returns false once too many in a row have been unreadable. Sound
    /// doesn't count, because a desktop can go on without it.
    private func read(_ bytes: Data) -> Bool {
        do throws(WireError) {
            let datagram = try MediaDatagram(bytes)
            let now = timing.now()
            // The sequence counts sound too, so both are measured.
            path.received(sequence: datagram.sequence, sent: datagram.sent, length: bytes.count, at: now)
            guard datagram.channel == .video else {
                sound?.receive(datagram.packet)
                return true
            }
            #if DAYLIGHT_SESSION_DIAGNOSTICS
            lastVideo = now
            #endif
            let ready = try pictures.receive(datagram.packet)
            unreadable = 0
            for picture in ready {
                passedAny = true
                decoding.take(picture)
            }
            recovery.videoCame(newest: pictures.newest, needsKeyframe: pictures.needsKeyframe,
                               passedAny: passedAny, at: now)
        } catch {
            unreadable += 1
        }
        return unreadable < Self.mostUnreadable
    }

    /// Asks again for a keyframe that is still needed, and ends a desktop
    /// whose pictures have stopped. That covers a Mac that has gone quiet,
    /// since no picture comes from one. Then tells the Mac how its media is
    /// arriving, whether or not any has: it lowers its bitrate for every
    /// second without a report. Nothing here waits for the decoder.
    private func check() {
        guard !isStopped else { return }
        let counts = decoding.counts
        let now = timing.now()
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        diagnostics.update(decoded: counts.decoded, awaitingKeyframe: counts.awaitsKeyframe,
                           assemblyNeedsKeyframe: pictures.needsKeyframe, lastVideo: lastVideo, at: now)
        #endif
        guard displays.check(at: now) else { return fail(.displayTimeout) }
        guard recovery.check(decoded: counts.decoded, awaitsKeyframe: counts.awaitsKeyframe, at: now) else {
            return fail(counts.decoded == 0 ? .firstPictureTimeout : .pictureStall)
        }
        let report = ReceiverReport(path: path.reading(at: now),
                                    skippedPictures: UInt32(truncatingIfNeeded: pictures.skippedPictures),
                                    rebuiltPackets: UInt32(truncatingIfNeeded: pictures.rebuiltPackets),
                                    concealedSound: sound?.concealed ?? 0)
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        diagnostics.report(newest: report.path.newest, datagrams: report.path.datagrams, queueMs: report.path.queue,
                           skipped: report.skippedPictures, refused: counts.refused, discarded: counts.discarded,
                           overflows: counts.overflows, at: now)
        #endif
        link.send(MediaMessage.report(report).bytes)
    }
}

#if DAYLIGHT_SESSION_DIAGNOSTICS
extension MediaReceiver: DiagnosedMedia {}
#endif

private extension Duration {
    var interval: DispatchTimeInterval {
        .nanoseconds(Int(self / .nanoseconds(1)))
    }
}
