import DaylightDirect
import Foundation
import os
import Testing
@testable import DaylightSharing

/// A stand-in Mac at the byte-stream boundary. It can send before the
/// client requests bytes, and can close while the client waits for a read.
final class SharingMac: ShareStream {
    private struct State {
        var input = Data()
        var read: (Int, @Sendable (Data?) -> Void)?
        var closed = false

        mutating func ready() -> (@Sendable () -> Void)? {
            guard let (count, completion) = read, closed || input.count >= count else { return nil }
            read = nil
            if closed { return { completion(nil) } }
            let data = input.prefix(count)
            input.removeFirst(count)
            return { completion(data) }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let (writes, output) = AsyncStream.makeStream(of: Data.self)

    func read(_ count: Int, then: @escaping @Sendable (Data?) -> Void) {
        let ready = state.withLock {
            precondition($0.read == nil)
            $0.read = (count, then)
            return $0.ready()
        }
        ready?()
    }

    func write(_ bytes: Data, then: @escaping @Sendable (Bool) -> Void) {
        output.yield(bytes)
        then(true)
    }

    func close() {
        let ready = state.withLock {
            $0.closed = true
            return $0.ready()
        }
        ready?()
        output.finish()
    }

    func give(_ body: Data) {
        let ready = state.withLock {
            $0.input.append(contentsOf: withUnsafeBytes(of: UInt32(body.count).bigEndian, Array.init))
            $0.input.append(body)
            return $0.ready()
        }
        ready?()
    }

    func give(_ frame: ShareFrame) { give(frame.wire) }

    func waitForClose() async {
        #expect(await writes.first { _ in true } == nil)
    }

    func next() async throws -> Data {
        let data = try #require(await writes.first { _ in true })
        #expect(try ShareWire.length(of: data.prefix(4)) == data.count - 4)
        return data.dropFirst(4)
    }

    func frame() async throws -> ShareFrame {
        try ShareFrame(wire: await next())
    }
}

/// Each test gets a private disposable document directory, and only the
/// system under test reads or writes inside its Received subdirectory.
final class SharingDesk {
    let mac: SharingMac
    let app: DesktopFileSharing
    let updates: AsyncStream<ShareUpdate>
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var folder: URL { root.appending(path: "Received", directoryHint: .isDirectory) }

    init(_ requested: SharingDirections = .all, failFirst: Bool = false) throws {
        let mac = SharingMac()
        self.mac = mac
        let (events, report) = AsyncStream.makeStream(of: ShareUpdate.self)
        updates = events
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let first = OSAllocatedUnfairLock(initialState: failFirst)
        app = DesktopFileSharing(requested: requested, receivedFolder: root.appending(path: "Received"), open: { _ in
            let fail = first.withLock { value in
                defer { value = false }
                return value
            }
            return fail ? nil : mac
        }, update: { report.yield($0) })
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { [weak mac] in
            mac?.close()
            report.finish()
        }
    }

    deinit {
        app.stop()
        try? FileManager.default.removeItem(at: root)
    }

    func next() async throws -> ShareUpdate {
        try #require(await updates.first { _ in true })
    }

    func connect(host: UInt8 = 15, client: UInt8 = 15, expected: SharingDirections = .all) async throws {
        #expect(try await mac.next() == Data([1, client]))
        mac.give(Data([1, host]))
        #expect(try await next() == .permissions(expected))
    }

    func row(_ state: ShareTransfer.State) async throws -> ShareTransfer {
        for await event in updates {
            guard case .transfer(let item) = event else { break }
            if item.state == state { return item }
            guard case .moving = item.state else { break }
        }
        throw ShareFileError.unavailable
    }
}
