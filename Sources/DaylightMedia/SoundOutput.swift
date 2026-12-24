import AVFAudio
import os

/// What plays sound: the device's output, or a stand-in for it in tests. One
/// queue uses it.
protocol SoundOutput: AnyObject, Sendable {
    /// Begins to read `ring` and play what comes out. Returns false if it
    /// can't. `changed` is called, on any thread, when the output has
    /// stopped because it changed, as when headphones are connected. It
    /// plays again once stopped and started.
    func start(_ ring: SoundRing, changed: @escaping @Sendable () -> Void) -> Bool

    /// Nothing reads the ring once this returns.
    func stop()
}

/// The device's own output, by way of the system's audio engine.
///
/// Whether the device may play, and what becomes of other apps' sound, is
/// for the app to say with its audio session.
final class EngineSoundOutput: SoundOutput, @unchecked Sendable {
    private let prepare: @Sendable (AVAudioEngine) throws -> Void
    private(set) var engine: AVAudioEngine?
    private var observer: (any NSObjectProtocol)?

    /// `prepare` is given each engine before it is used. Tests have it play
    /// to memory, so that nothing is heard.
    init(prepare: @escaping @Sendable (AVAudioEngine) throws -> Void = { _ in }) {
        self.prepare = prepare
    }

    deinit { stop() }

    func start(_ ring: SoundRing, changed: @escaping @Sendable () -> Void) -> Bool {
        stop()
        // An engine that has stopped may keep the form of an output that is
        // gone, so each start has a new one.
        let engine = AVAudioEngine()
        do {
            try prepare(engine)
            // Connecting anything to an output that isn't there is an error
            // that ends the app.
            let output = engine.outputNode.outputFormat(forBus: 0)
            guard output.channelCount > 0, output.sampleRate > 0,
                  let read = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(SoundFormat.rate),
                                           channels: AVAudioChannelCount(SoundFormat.channels), interleaved: true),
                  let mixed = AVAudioFormat(standardFormatWithSampleRate: Double(SoundFormat.rate),
                                            channels: AVAudioChannelCount(SoundFormat.channels)) else {
                Self.log.error("There is no output for sound")
                return false
            }
            // This runs on the thread that plays, where nothing may wait or
            // take memory.
            let source = AVAudioSourceNode(format: read) { _, _, _, list in
                let buffer = UnsafeMutableAudioBufferListPointer(list)[0]
                ring.read(into: UnsafeMutableBufferPointer(buffer))
                return noErr
            }
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: mixed)
            try engine.start()
        } catch {
            Self.log.error("Sound can't play: \(String(describing: error), privacy: .public)")
            return false
        }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: nil) { _ in changed() }
        self.engine = engine
        return true
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.stop()
        engine = nil
    }

    private static let log = Logger(subsystem: "app.daylight.kit", category: "sound")
}
