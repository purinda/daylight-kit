import CryptoKit
import DaylightDirect
import DaylightWire
import Foundation
import Testing
@testable import DaylightSharing

struct DesktopFileSharingTests {
    @Test func startsOnlyWithAGrantAndRetriesOnlyBeforeOpening() async throws {
        let denied = try SharingDesk([])
        #expect(try await denied.next() == .permissions([]))
        let desk = try SharingDesk([.sendText, .receiveFiles], failFirst: true)
        #expect(try await desk.next() == .unreachable)
        desk.app.retry()
        try await desk.connect(host: 10, client: 9, expected: .sendText)
        desk.app.retry()
        desk.app.sendText("")
        desk.app.sendText("Hello 🌞")
        #expect(try await desk.mac.frame() == ShareFrame(1, .text("Hello 🌞")))
        desk.mac.give(ShareFrame(1, .text("Blocked")))
        #expect(try await desk.next() == .stopped)
    }

    @Test func repeatedCopiesAreDistinctButReplayedFramesFailClosed() async throws {
        let desk = try SharingDesk()
        try await desk.connect()
        for id in 1...2 {
            desk.mac.give(ShareFrame(UInt64(id), .text("word")))
            #expect(try await desk.next() == .textFromMac("word"))
        }
        desk.mac.give(ShareFrame(2, .text("replay")))
        #expect(try await desk.next() == .stopped)
    }

    @Test func unsupportedFilesAreDeclinedWithoutLosingSharing() async throws {
        let desk = try SharingDesk()
        try await desk.connect()
        desk.mac.give(ShareFrame(1, .offer(0, ".hidden")))
        #expect(try await desk.mac.frame() == ShareFrame(1, .decline))
        #expect(try await desk.row(.failed).savedAt == nil)
        desk.mac.give(ShareFrame(2, .offer(0, "Visible")))
        #expect(try await desk.mac.frame() == ShareFrame(2, .accept))
        desk.mac.give(ShareFrame(2, .finish(Data(SHA256.hash(data: Data())))))
        #expect(try await desk.mac.frame() == ShareFrame(2, .committed))
        #expect(try await desk.row(.done).savedAt?.lastPathComponent == "Visible")
    }

    @Test func localStopClosesOnlySharingAndDoesNotRetry() async throws {
        let desk = try SharingDesk()
        try await desk.connect()
        desk.mac.give(ShareFrame(1, .offer(5, "Interrupted")))
        #expect(try await desk.mac.frame() == ShareFrame(1, .accept))
        desk.app.stop()
        desk.app.retry()
        desk.app.sendText("late")
        await desk.mac.waitForClose()
        #expect(try FileManager.default.contentsOfDirectory(atPath: desk.folder.path).isEmpty)
    }

    @Test func aStalledUploadAllowsTextAndAConcurrentDownload() async throws {
        let desk = try SharingDesk()
        try await desk.connect()
        let chunk = Data(repeating: 93, count: ShareWire.chunkLimit)
        var bytes = Data(repeating: 93, count: 2 * ShareWire.window)
        bytes.append(contentsOf: [1, 2, 3])
        let selected = desk.root.appending(path: "Pages.pdf")
        try bytes.write(to: selected)
        desk.app.sendFile(at: selected)
        let sending = try await desk.row(.moving(0))
        #expect(sending.direction == .sending)
        #expect(try await desk.mac.frame() == ShareFrame(1, .offer(UInt64(bytes.count), "Pages.pdf")))
        desk.mac.give(ShareFrame(1, .accept))
        for index in 0..<8 {
            let expected = ShareFrame(1, .chunk(UInt64(index * chunk.count), chunk))
            #expect(try await desk.mac.frame() == expected)
        }
        // The socket accepted the full window. No disk credit has arrived.
        desk.app.sendText("still responsive")
        #expect(try await desk.mac.frame() == ShareFrame(1, .text("still responsive")))

        desk.mac.give(ShareFrame(1, .offer(3, "Reply")))
        let receiving = try await desk.row(.moving(0))
        #expect(receiving.direction == .receiving)
        #expect(receiving.id != sending.id)
        #expect(try await desk.mac.frame() == ShareFrame(1, .accept))
        let reply = Data([4, 5, 6])
        desk.mac.give(ShareFrame(1, .chunk(0, reply)))
        desk.mac.give(ShareFrame(1, .finish(Data(SHA256.hash(data: reply)))))
        #expect(try await desk.mac.frame() == ShareFrame(1, .committed))
        let saved = try await desk.row(.done)
        #expect(saved.id == receiving.id)
        #expect(try Data(contentsOf: #require(saved.savedAt)) == reply)

        for index in 8..<16 {
            if index.isMultiple(of: 4) {
                desk.mac.give(ShareFrame(1, .progress(UInt64((index - 4) * chunk.count))))
            }
            let expected = ShareFrame(1, .chunk(UInt64(index * chunk.count), chunk))
            #expect(try await desk.mac.frame() == expected)
        }
        desk.mac.give(ShareFrame(1, .progress(UInt64(2 * ShareWire.window))))
        #expect(try await desk.mac.frame() == ShareFrame(1, .chunk(1_048_576, Data([1, 2, 3]))))
        #expect(try await desk.mac.frame() == ShareFrame(1, .finish(Data(SHA256.hash(data: bytes)))))
        desk.mac.give(ShareFrame(1, .committed))
        let sent = try await desk.row(.done)
        #expect(sent.id == sending.id)
        #expect(sent.savedAt == nil)
    }

    @Test func sendsCreditAfterWritingAndCommitsOnlyAfterFinishing() async throws {
        let desk = try SharingDesk()
        try await desk.connect()
        let chunk = Data(repeating: 3, count: ShareWire.chunkLimit)
        let bytes = Data(repeating: 3, count: ShareWire.window)
        desk.mac.give(ShareFrame(12, .offer(UInt64(bytes.count), "Large")))
        #expect(try await desk.mac.frame() == ShareFrame(12, .accept))
        for index in 0..<8 {
            desk.mac.give(ShareFrame(12, .chunk(UInt64(index * chunk.count), chunk)))
            if (index + 1).isMultiple(of: 4) {
                let boundary = UInt64((index + 1) * chunk.count)
                #expect(try await desk.mac.frame() == ShareFrame(12, .progress(boundary)))
                #expect(try FileManager.default.contentsOfDirectory(atPath: desk.folder.path).isEmpty)
            }
        }
        desk.mac.give(ShareFrame(12, .finish(Data(SHA256.hash(data: bytes)))))
        #expect(try await desk.mac.frame() == ShareFrame(12, .committed))
        #expect(try Data(contentsOf: desk.folder.appending(path: "Large")) == bytes)
    }

    @Test func localCancellationDrainsOnlyAlreadyValidData() async throws {
        let desk = try SharingDesk()
        try await desk.connect()
        desk.mac.give(ShareFrame(8, .offer(1, "Cancelled")))
        #expect(try await desk.mac.frame() == ShareFrame(8, .accept))
        let row = try await desk.row(.moving(0))
        desk.app.cancel(row.id)
        #expect(try await desk.mac.frame() == ShareFrame(8, .cancelReceiver))
        #expect(try await desk.row(.cancelled).id == row.id)
        let byte = Data([3])
        desk.mac.give(ShareFrame(8, .chunk(0, byte)))
        desk.mac.give(ShareFrame(8, .finish(Data(SHA256.hash(data: byte)))))
        desk.mac.give(ShareFrame(1, .text("still connected")))
        #expect(try await desk.next() == .textFromMac("still connected"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: desk.folder.path).isEmpty)
        desk.mac.give(ShareFrame(8, .chunk(1, byte)))
        #expect(try await desk.next() == .stopped)
    }

    @Test func senderCancelMayCrossAcceptanceAndReceiverCancel() async throws {
        let desk = try SharingDesk()
        try await desk.connect()
        let selected = desk.root.appending(path: "Empty")
        try Data().write(to: selected)
        desk.app.sendFile(at: selected)
        #expect(try await desk.mac.frame() == ShareFrame(1, .offer(0, "Empty")))
        let sending = try await desk.row(.moving(0))
        desk.app.cancel(sending.id)
        #expect(try await desk.mac.frame() == ShareFrame(1, .cancelSender))
        #expect(try await desk.row(.cancelled).id == sending.id)
        desk.mac.give(ShareFrame(1, .accept))
        desk.mac.give(ShareFrame(1, .cancelReceiver))
        desk.app.sendFile(at: selected)
        #expect(try await desk.mac.frame() == ShareFrame(2, .offer(0, "Empty")))
        desk.mac.give(ShareFrame(2, .decline))
        #expect(try await desk.row(.declined).id != sending.id)
    }

    @Test(arguments: [true, false]) func revocationAndBadDigestNeverPublish(_ revoke: Bool) async throws {
        let desk = try SharingDesk()
        try await desk.connect()
        desk.mac.give(ShareFrame(1, .offer(1, "Unverified")))
        #expect(try await desk.mac.frame() == ShareFrame(1, .accept))
        _ = try await desk.row(.moving(0))
        desk.mac.give(ShareFrame(1, .chunk(0, Data([1]))))
        _ = try await desk.row(.moving(1))
        if revoke { desk.mac.close() }
        else { desk.mac.give(ShareFrame(1, .finish(Data(repeating: 0, count: 32)))) }
        #expect(try await desk.next() == .stopped)
        #expect(try FileManager.default.contentsOfDirectory(atPath: desk.folder.path).isEmpty)
    }

    @Test func invalidProgressOffsetsAndOverrunsFailClosed() throws {
        var sender = SendWindow(id: 1)
        #expect(throws: WireError.self) { try sender.receive(.committed) }
        sender.phase = .sending
        sender.sent = 7
        _ = try sender.receive(.progress(4))
        for offset: UInt64 in [0, 3, 4, 8] {
            #expect(throws: WireError.self) { try sender.receive(.progress(offset)) }
        }

        var receiver = ReceiveWindow(id: 1, size: 2_000_000)
        receiver.phase = .receiving
        let chunk = Data(repeating: 2, count: ShareWire.chunkLimit)
        #expect(throws: WireError.self) { try receiver.receive(.chunk(1, chunk)) }
        for _ in 0..<8 { try receiver.receive(.chunk(receiver.received, chunk)) }
        #expect(throws: WireError.self) { try receiver.receive(.chunk(receiver.received, chunk)) }
        #expect(throws: WireError.self) { try receiver.receive(.finish(Data(repeating: 0, count: 32))) }
    }
}
