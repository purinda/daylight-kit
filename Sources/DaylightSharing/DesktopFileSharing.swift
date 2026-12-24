import DaylightDirect
import DaylightWire
import Foundation
import os

/// Clipboard and files on the paired Mac's desktop. Keep one instance
/// while the desktop plays. Sharing starts on creation and ends with the
/// desktop, on stop, or when this object is released.
public final class DesktopFileSharing: Sendable {
    private let core: ShareSession

    public convenience init(session: DirectSession, receivedFolder: URL,
                            update: @escaping @MainActor @Sendable (ShareUpdate) -> Void) {
        self.init(requested: session.sharing, receivedFolder: receivedFolder, open: { [weak session] queue in
            guard let session else { throw CancellationError() }
            do {
                return DirectShareStream(connection: try await session.openStream(on: queue))
            } catch {
                if session.canOpenStream { return nil }
                throw error
            }
        }, update: update)
    }

    init(requested: SharingDirections, receivedFolder: URL, open: @escaping ShareSession.Open,
         update: @escaping @MainActor @Sendable (ShareUpdate) -> Void) {
        core = ShareSession(requested, receivedFolder, open, update)
        core.queue.async { [core] in core.start() }
    }

    deinit { core.stop() }

    /// Explicit paste only. The library never reads the device pasteboard.
    public func sendText(_ text: String) {
        guard ShareWire.valid(text: text) else { return }
        core.queue.async { [core] in core.paste(text) }
    }

    /// The URL returned by the document picker. Sharing holds security
    /// scope while reading the file. A second simultaneous send fails.
    public func sendFile(at url: URL) {
        core.queue.async { [core] in core.offer(url) }
    }

    /// Cancels a transfer identified by its local ShareTransfer ID.
    public func cancel(_ id: Int) {
        core.queue.async { [core] in core.cancel(id) }
    }

    /// Try again following an unreachable update, before a stream exists.
    public func retry() {
        core.queue.async { [core] in core.start() }
    }

    /// Stops sharing only. Suppresses pending callbacks to the app.
    public func stop() {
        core.stop()
    }
}

/// All mutable protocol state belongs to queue. The lifetime gate also
/// suppresses callbacks already dispatched to the main actor on local stop.
final class ShareSession: @unchecked Sendable {
    typealias Open = @Sendable (DispatchQueue) async throws -> (any ShareStream)?
    typealias Update = @MainActor @Sendable (ShareUpdate) -> Void
    private enum Phase { case idle, opening, handshake, ready, ended }
    private enum Lifetime { case active, failed, stopped }

    let queue = DispatchQueue(label: "org.nerdstorm.daylight.sharing")
    let reader = DispatchQueue(label: "org.nerdstorm.daylight.upload", qos: .utility)
    let writer = DispatchQueue(label: "org.nerdstorm.daylight.download", qos: .utility)
    let folder: URL
    private let requested: SharingDirections
    private let open: Open
    private let update: Update
    private let lifetime = OSAllocatedUnfairLock(initialState: Lifetime.active)
    private var phase = Phase.idle
    private var opening: Task<Void, Never>?
    private var stream: (any ShareStream)?
    private var sentText: UInt64 = 0
    private var receivedText: UInt64 = 0
    // Reserve two slots for a chunk or finish and cancellation, plus
    // three more for two progress receipts and a commit or cancellation.
    private static let actionLimit = 8
    private static let outputLimit = actionLimit + 5
    private var output: [Data] = []
    private var pendingEvents = 0
    private var lastSend = ContinuousClock.now
    private(set) var allowed: SharingDirections = []
    var nextRow = 1
    var lastOffer: UInt64 = 0
    var lastReceived: UInt64 = 0
    var upload: Upload?
    var download: Download?
    var cancelled: [SendWindow] = []
    var draining: ReceiveWindow?

    init(_ requested: SharingDirections, _ folder: URL, _ open: @escaping Open, _ update: @escaping Update) {
        self.requested = requested.intersection(.all)
        self.folder = folder
        self.open = open
        self.update = update
    }

    var live: Bool { lifetime.withLock { $0 == .active } }
    var idle: Bool { output.isEmpty }
    var acceptsAction: Bool { live && output.count < Self.actionLimit }

    func start() {
        guard live, phase == .idle else { return }
        guard !requested.isEmpty else {
            phase = .ready
            return emit(.permissions([]))
        }
        phase = .opening
        opening = Task { [weak self, queue, open] in
            do {
                let stream = try await open(queue)
                queue.async { [weak self] in
                    guard let self, live else {
                        stream?.close()
                        return
                    }
                    opening = nil
                    guard let stream else {
                        phase = .idle
                        return emit(.unreachable)
                    }
                    begin(stream)
                }
            } catch {
                queue.async { [weak self] in self?.fail() }
            }
        }
    }

    private func begin(_ stream: any ShareStream) {
        self.stream = stream
        phase = .handshake
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            if self?.phase == .handshake { self?.fail() }
        }
        enqueue(Data([1, requested.rawValue]))
        receive()
    }

    private func receive() {
        stream?.receive { [weak self, queue] bytes in
            queue.async { [weak self] in
                guard let self, live else { return }
                guard let bytes else { return fail() }
                do {
                    if phase == .handshake {
                        allowed = requested.agreed(withHost: try ShareWire.grant(bytes))
                        phase = .ready
                        emit(.permissions(allowed))
                        watch()
                    } else {
                        try handle(ShareFrame(wire: bytes))
                    }
                    if live { receive() }
                } catch { fail() }
            }
        }
    }

    private func handle(_ frame: ShareFrame) throws {
        switch frame.body {
        case .text(let text):
            guard allowed.contains(.receiveText), receivedText < .max, frame.id == receivedText + 1 else {
                throw WireError.malformed
            }
            receivedText = frame.id
            emit(.textFromMac(text))
        case .offer(let size, let name):
            try offered(frame.id, size: size, name: name)
        case .chunk, .finish, .cancelSender:
            try received(frame)
        case .accept, .decline, .progress, .committed, .cancelReceiver:
            try replied(frame)
        }
    }

    func paste(_ text: String) {
        guard allowed.contains(.sendText), acceptsAction, sentText < .max else { return }
        sentText += 1
        send(sentText, .text(text))
    }

    func send(_ id: UInt64, _ body: ShareFrame.Body) {
        enqueue(ShareFrame(id, body).wire)
    }

    private func enqueue(_ data: Data) {
        guard live, output.count < Self.outputLimit else { return fail() }
        output.append(data)
        if output.count == 1 { writeHead() }
    }

    private func writeHead() {
        lastSend = .now
        stream?.send(output[0]) { [weak self, queue] ok in
            queue.async { [weak self] in
                guard let self, live else { return }
                guard ok else { return fail() }
                output.removeFirst()
                if output.isEmpty { readNextChunk() } else { writeHead() }
            }
        }
    }

    /// Publication and its receipt must both still be possible. A local
    /// stop is serialized with the final exclusive rename.
    func publish(_ ready: ShareDestination.Ready) throws -> URL {
        try lifetime.withLock { state in
            guard state == .active, allowed.contains(.receiveFiles), output.count < Self.outputLimit else {
                throw ShareFileError.unavailable
            }
            return try ready.publish()
        }
    }

    func emit(_ event: ShareUpdate) {
        // Bound queued clipboard data even if the app's main thread stalls.
        guard pendingEvents < 256 else { return fail() }
        pendingEvents += 1
        DispatchQueue.main.async { [weak self, lifetime, update] in
            let state = lifetime.withLock { $0 }
            // An already published file must remain visible even if the
            // peer closed before the main actor handled its receipt.
            if state == .active { update(event) }
            else if state == .failed, case .transfer = event { update(event) }
            self?.queue.async { [weak self] in self?.pendingEvents -= 1 }
        }
    }

    private func watch() {
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, live else { return }
            let stale = ContinuousClock.now - .seconds(30)
            if !output.isEmpty, lastSend < stale { return fail() }
            if let upload, upload.lastActivity < stale { cancel(upload.row.id, as: .failed) }
            if let download, download.lastActivity < stale { cancel(download.row.id, as: .failed) }
            watch()
        }
    }

    func stop() {
        lifetime.withLock { $0 = .stopped }
        queue.async { [self] in close() }
    }

    func fail() {
        let notify = lifetime.withLock { state in
            guard state == .active else { return false }
            state = .failed
            return true
        }
        close()
        if notify {
            DispatchQueue.main.async { [lifetime, update] in
                if lifetime.withLock({ $0 == .failed }) { update(.stopped) }
            }
        }
    }

    private func close() {
        guard phase != .ended else { return }
        phase = .ended
        opening?.cancel()
        opening = nil
        stream?.close()
        stream = nil
        allowed = []
        output.removeAll()
        upload?.cancelOpening()
        upload = nil
        download = nil
        cancelled.removeAll()
        draining = nil
    }
}
