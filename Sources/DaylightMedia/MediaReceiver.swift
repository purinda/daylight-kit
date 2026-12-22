import DaylightDirect
import DaylightWire
import Foundation
import os

/// Where datagrams come from: a session's ``MediaLink``, or a stand-in for
/// it in tests.
protocol DatagramSource: Sendable {
    /// Passes on the next datagram, or nil once there are no more.
    func receiveDatagram(_ completion: @escaping @Sendable (Data?) -> Void)
    /// Ends the desktop because its media can't go on.
    func fail()
}

extension MediaLink: DatagramSource {}

/// Turns a session's datagrams into whole pictures.
///
/// It asks for a datagram only once it has dealt with the last, and works on
/// a queue of its own, because the session's must never wait. Sound and the
/// Mac's messages about its media are not read yet, and nothing asks the Mac
/// for a keyframe yet when one is needed.
final class MediaReceiver: SessionMedia, @unchecked Sendable {
    /// So many datagrams in a row that can't be read end the desktop.
    static let mostUnreadable = 256

    private let source: any DatagramSource
    private let show: @Sendable (EncodedPicture) -> Void
    private let queue = DispatchQueue(label: "app.daylight.kit.media", qos: .userInteractive)
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    // Both belong to `queue`.
    private var pictures: PictureStream
    private var unreadable = 0

    /// `show` is given each picture in turn, on the receiver's own queue. No
    /// more datagrams are taken until it returns.
    init(codec: VideoCodec, from source: any DatagramSource, show: @escaping @Sendable (EncodedPicture) -> Void) {
        pictures = PictureStream(codec: codec)
        self.source = source
        self.show = show
    }

    func start() {
        receiveNext()
    }

    func receive(_ message: Data) {}

    /// No picture is given out after this, except one already on its way.
    func stop() {
        stopped.withLock { $0 = true }
    }

    private func receiveNext() {
        source.receiveDatagram { [weak self] datagram in
            guard let self else { return }
            queue.async { self.take(datagram) }
        }
    }

    private func take(_ datagram: Data?) {
        guard !stopped.withLock(\.self) else { return }
        guard let datagram, read(datagram) else {
            stop()
            return source.fail()
        }
        receiveNext()
    }

    /// Returns false once too many in a row have been unreadable.
    private func read(_ bytes: Data) -> Bool {
        do throws(WireError) {
            let datagram = try MediaDatagram(bytes)
            guard datagram.channel == .video else { return true }
            let ready = try pictures.receive(datagram.packet)
            unreadable = 0
            for picture in ready where !stopped.withLock(\.self) { show(picture) }
        } catch {
            unreadable += 1
        }
        return unreadable < Self.mostUnreadable
    }
}
