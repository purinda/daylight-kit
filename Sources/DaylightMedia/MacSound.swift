import Foundation
import os

/// The sound of a desktop that is playing: see ``DesktopMedia/sound``. It is
/// silent until started, and for good once the desktop has ended.
///
/// It plays to the device's output as the app's audio session allows, so
/// activate that first. Whatever goes wrong with the sound, the desktop goes
/// on.
public final class MacSound: @unchecked Sendable {
    /// Between two looks at what to play.
    private static let look: DispatchTimeInterval = .milliseconds(5)
    /// The most packets that wait while the output starts, about a second
    /// and a half. Then they are passed over, so that an output that never
    /// answers can't use up the memory.
    static let mostWaiting = 512

    private let output: any SoundOutput
    private let now: @Sendable () -> ContinuousClock.Instant
    private let makeDecoder: @Sendable () -> SoundDecoder?
    /// How long to stay silent once the output has changed. The system tells
    /// the app and the kit of that in no set order, and an app that pauses
    /// when headphones are unplugged must get to stop this first, or it would
    /// be heard aloud.
    private let pause: DispatchTimeInterval
    /// How long to wait before trying again an output that didn't come back.
    private let retry: DispatchTimeInterval
    /// Sound has a queue of its own, so that nothing else waits for it.
    private let queue = DispatchQueue(label: "app.daylight.kit.sound", qos: .userInteractive)
    private let ring = SoundRing()
    private let lost = OSAllocatedUnfairLock(initialState: UInt32(0))
    private let waiting = OSAllocatedUnfairLock(initialState: 0)
    // The rest belongs to `queue`.
    private var sounds = SoundQueue()
    // Both are set only while it plays.
    private var decoder: SoundDecoder?
    private var looks: (any DispatchSourceTimer)?
    private var nextTry: DispatchWorkItem?
    /// The app wants it to play, whether or not the output can.
    private var isWanted = false
    private var hasEnded = false

    init(output: any SoundOutput = EngineSoundOutput(),
         decoder: @escaping @Sendable () -> SoundDecoder? = { SoundDecoder() },
         pause: DispatchTimeInterval = .milliseconds(100), retry: DispatchTimeInterval = .seconds(1),
         now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.output = output
        makeDecoder = decoder
        self.pause = pause
        self.retry = retry
        self.now = now
    }

    deinit {
        looks?.cancel()
        output.stop()
    }

    /// Plays the desktop's sound from now on, afresh if it already did.
    /// Returns false if this device can't play it now, or the desktop has
    /// ended. This may take a while, so don't call it on the main thread.
    public func start() -> Bool {
        queue.sync {
            guard !hasEnded else { return false }
            isWanted = true
            begin()
            if looks == nil { isWanted = false }
            return isWanted
        }
    }

    /// Stops playing. What comes until the next start is never heard.
    public func stop() {
        queue.sync {
            isWanted = false
            halt()
        }
    }

    /// Takes a packet from the sound channel, and returns at once. One that
    /// isn't sound is passed over.
    func receive(_ packet: Data) {
        let isRoom = waiting.withLock { waiting in
            guard waiting < Self.mostWaiting else { return false }
            waiting += 1
            return true
        }
        guard isRoom else { return }
        queue.async { [self] in
            waiting.withLock { $0 -= 1 }
            // Nothing is decoded that nobody hears.
            guard looks != nil, (try? sounds.receive(packet, at: now())) != nil else { return }
            play()
        }
    }

    /// Stops for good, since the desktop has ended. It returns at once.
    func end() {
        queue.async { [self] in
            hasEnded = true
            isWanted = false
            halt()
        }
    }

    /// How many packets were lost for good, or came too late to be heard.
    var concealed: UInt32 { lost.withLock { $0 } }

    /// How many packets wait for their turn. For tests.
    var waits: Int { waiting.withLock { $0 } }

    /// Returns once what came before has been dealt with. For tests.
    func settle() {
        queue.sync {}
    }

    private func begin() {
        halt()
        // The system's decoder is no use once its audio services have been
        // restarted, so each start has a new one.
        guard let decoder = makeDecoder() else { return }
        sounds = SoundQueue()
        ring.clear()
        guard output.start(ring, changed: { [weak self] in
            guard let self else { return }
            queue.async { [self] in outputChanged() }
        }) else { return }
        self.decoder = decoder
        let looks = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        looks.schedule(deadline: .now() + Self.look, repeating: Self.look, leeway: .microseconds(500))
        looks.setEventHandler { [weak self] in self?.play() }
        looks.resume()
        self.looks = looks
    }

    /// Goes on with the new output, unless the app stops it meanwhile.
    private func outputChanged() {
        guard isWanted else { return }
        halt()
        beginAgain(after: pause)
    }

    /// Until there is an output that works, it keeps trying, since nothing
    /// says when that is.
    private func beginAgain(after wait: DispatchTimeInterval) {
        let next = DispatchWorkItem { [weak self] in
            guard let self, isWanted else { return }
            begin()
            if looks == nil { beginAgain(after: retry) }
        }
        nextTry = next
        queue.asyncAfter(deadline: .now() + wait, execute: next)
    }

    private func halt() {
        nextTry?.cancel()
        nextTry = nil
        looks?.cancel()
        looks = nil
        output.stop()
        decoder = nil
    }

    private func play() {
        guard let decoder else { return }
        let before = sounds.concealed
        let (buffered, reads) = ring.state
        for step in sounds.next(buffered: buffered, reads: reads, at: now()) {
            // What can't be decoded is as good as lost.
            if case .packet(let packet) = step, decoder.decode(packet, use: { ring.write($0) }) { continue }
            _ = decoder.decode(nil) { ring.write($0) }
        }
        let more = sounds.concealed &- before
        if more > 0 { lost.withLock { $0 &+= more } }
    }
}
