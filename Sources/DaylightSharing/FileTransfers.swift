import DaylightWire
import Foundation

extension ShareSession {
    /// Disk operations cannot hold up clipboard delivery or each other.
    /// No worker owns session state. The completion checks the wire ID
    /// because a cancelled transfer may already have a successor.
    private func perform<T: Sendable>(on worker: DispatchQueue, _ operation: @escaping @Sendable () throws -> T,
                                      then: @escaping @Sendable (ShareSession, T?) -> Void) {
        worker.async { [weak self, queue] in
            guard self?.live == true else { return }
            let value = try? operation()
            queue.async { [weak self] in
                guard let self, live else { return }
                then(self, value)
            }
        }
    }

    private func row(_ name: String, _ direction: ShareTransfer.Direction) -> ShareTransfer {
        defer { nextRow += 1 }
        return ShareTransfer(id: nextRow, name: name, direction: direction, state: .moving(0))
    }

    private func progress(_ row: inout ShareTransfer, _ offset: UInt64, of size: UInt64) {
        guard size > 0, case .moving(let previous) = row.state else { return }
        let fraction = Double(offset) / Double(size)
        guard fraction >= previous + 0.01 || fraction == 1 else { return }
        row.state = .moving(fraction)
        emit(.transfer(row))
    }

    // MARK: To the Mac

    func offer(_ url: URL) {
        guard live, allowed.contains(.sendFiles) else { return }
        var item = row(url.lastPathComponent, .sending)
        guard upload == nil, acceptsAction, lastOffer < .max else {
            item.state = .failed
            return emit(.transfer(item))
        }
        lastOffer += 1
        let id = lastOffer
        let sending = Upload(item, id: id)
        upload = sending
        emit(.transfer(item))
        perform(on: reader, { [selection = sending.selection] in
            try selection.open(url)
        }) { session, file in
            guard let active = session.upload, active.window.id == id else { return }
            guard let file, session.acceptsAction else { return session.endUpload(.failed) }
            active.source = file
            active.window.phase = .offered
            active.lastActivity = .now
            session.send(id, .offer(file.size, active.row.name))
        }
    }

    func replied(_ frame: ShareFrame) throws {
        if let index = cancelled.firstIndex(where: { $0.id == frame.id }) {
            if try cancelled[index].receive(frame.body) != nil { cancelled.remove(at: index) }
            return
        }
        guard let upload, upload.window.id == frame.id else { throw WireError.malformed }
        if let state = try upload.window.receive(frame.body) { return endUpload(state) }
        upload.lastActivity = .now
        if let source = upload.source {
            progress(&upload.row, upload.window.written, of: source.size)
        }
        readNextChunk()
    }

    /// Wait for the preceding socket send AND the receiver's disk credit.
    /// Each read returns a single chunk, or EOF after one final change check.
    func readNextChunk() {
        guard let upload, let file = upload.source, upload.window.hasCredit,
              !upload.reading, idle, live else { return }
        let id = upload.window.id
        let offset = upload.window.sent
        upload.reading = true
        perform(on: reader, { try file.read(at: offset) }) { session, bytes in
            guard let active = session.upload, active.window.id == id else { return }
            guard let bytes else { return session.cancel(active.row.id, as: .failed) }
            active.reading = false
            active.lastActivity = .now
            if bytes.isEmpty {
                active.window.phase = .awaitingCommit
                active.source = nil
                session.send(id, .finish(Data(active.hash.finalize())))
            } else {
                active.hash.update(data: bytes)
                active.window.sent += UInt64(bytes.count)
                session.send(id, .chunk(offset, bytes))
            }
        }
    }

    private func endUpload(_ state: ShareTransfer.State) {
        guard let upload else { return }
        upload.cancelOpening()
        self.upload = nil
        upload.row.state = state
        emit(.transfer(upload.row))
    }

    // MARK: From the Mac

    func offered(_ id: UInt64, size: UInt64, name: String) throws {
        guard allowed.contains(.receiveFiles), download == nil, id > lastReceived else { throw WireError.malformed }
        lastReceived = id
        draining = nil
        let item = row(name, .receiving)
        download = Download(item, id: id, size: size)
        emit(.transfer(item))
        perform(on: writer, { [folder] in try ShareDestination(folder: folder, name: name, size: size) }) {
            session, file in
            guard let active = session.download, active.window.id == id else { return }
            guard let file else {
                session.draining = active.window
                session.endDownload(.failed)
                return session.send(id, .decline)
            }
            active.destination = file
            active.window.phase = .receiving
            active.lastActivity = .now
            session.send(id, .accept)
        }
    }

    func received(_ frame: ShareFrame) throws {
        if draining?.id == frame.id {
            try draining?.receive(frame.body)
            if frame.body == .cancelSender { draining = nil }
            return
        }
        guard let download, download.window.id == frame.id else { throw WireError.malformed }
        try download.window.receive(frame.body)
        if frame.body == .cancelSender { return endDownload(.cancelled) }
        if case .chunk(_, let data) = frame.body { download.batch.append(data) }
        download.lastActivity = .now
        writeNextBatch()
    }

    /// At most a window of bytes is split between the current disk write
    /// and one pending batch. A finish may arrive before either completes.
    private func writeNextBatch() {
        guard let download, let file = download.destination, !download.writing else { return }
        let id = download.window.id
        let offset = download.written
        if download.batch.isEmpty {
            if download.window.phase == .verified { flush(file, id: id) }
            return
        }
        let bytes = download.batch
        download.batch = Data()
        download.writing = true
        perform(on: writer, { try file.write(bytes, at: offset) }) { session, result in
            guard let active = session.download, active.window.id == id else { return }
            guard result != nil else { return session.cancel(active.row.id, as: .failed) }
            active.writing = false
            active.lastActivity = .now
            active.written += UInt64(bytes.count)
            let interval = UInt64(ShareWire.receipt)
            if active.window.phase == .receiving, active.written / interval > active.window.reported / interval {
                active.window.reported = active.written
                session.send(id, .progress(active.written))
            }
            session.progress(&active.row, active.written, of: active.window.size)
            session.writeNextBatch()
        }
    }

    private func flush(_ file: ShareDestination, id: UInt64) {
        download?.writing = true
        perform(on: writer, { try file.flush() }) { session, ready in
            guard let active = session.download, active.window.id == id else { return }
            guard let ready, let saved = try? session.publish(ready) else {
                return session.cancel(active.row.id, as: .failed)
            }
            active.row.savedAt = saved
            session.draining = active.window
            session.endDownload(.done)
            session.send(id, .committed)
        }
    }

    private func endDownload(_ state: ShareTransfer.State) {
        guard let download else { return }
        self.download = nil
        download.row.state = state
        emit(.transfer(download.row))
    }

    // MARK: Local cancellation

    func cancel(_ id: Int, as state: ShareTransfer.State = .cancelled) {
        guard live else { return }
        if let upload, upload.row.id == id {
            let window = upload.window
            endUpload(state)
            if window.phase != .opening {
                if cancelled.count == 8 { cancelled.removeFirst() }
                cancelled.append(window)
                send(window.id, .cancelSender)
            }
        } else if let download, download.row.id == id {
            draining = download.window
            endDownload(state)
            send(download.window.id, .cancelReceiver)
        }
    }
}
