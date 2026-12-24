import DaylightDirect
import DaylightWire
import Foundation
import Testing
@testable import DaylightSharing

struct ShareFrameTests {
    @Test func unfinishedFilesHaveNoPublishedURL() {
        let pending = ShareTransfer(id: 1, name: "Draft.pdf", direction: .receiving, state: .moving(0))
        #expect(pending.savedAt == nil)
    }

    @Test func grantRespectsBothEnds() throws {
        let directions: [(SharingDirections, SharingDirections)] = [
            (.sendText, .receiveText), (.receiveText, .sendText),
            (.sendFiles, .receiveFiles), (.receiveFiles, .sendFiles)
        ]
        for (host, client) in directions {
            let grant = try ShareWire.grant(Data([1, host.rawValue]))
            #expect(SharingDirections.all.agreed(withHost: grant) == client)
            #expect(client.agreed(withHost: grant) == client)
            #expect(host.agreed(withHost: grant).isEmpty)
        }
        for bytes: [UInt8] in [[1], [1, 0, 1], [1, 16], [2, 15]] {
            #expect(throws: WireError.self) { try ShareWire.grant(Data(bytes)) }
        }
    }

    @Test func lengthIsBoundedBeforeReceivingTheBody() throws {
        #expect(try ShareWire.length(of: Data([0, 0, 0, 2])) == 2)
        #expect(try ShareWire.length(of: Data([0, 1, 0, 22])) == 65_558)
        for bytes: [UInt8] in [[0, 0, 0, 0], [0, 0, 0, 13], [0, 1, 0, 23], [0, 0, 0]] {
            #expect(throws: WireError.self) { try ShareWire.length(of: Data(bytes)) }
        }
    }

    @Test func matchesHostV1() throws {
        let offer = Data([1, 2, 0, 0, 0, 10, 0, 0, 0, 0, 0, 0, 1, 2,
                          0, 0, 0, 2, 0, 0, 0, 0, 0xC3, 0xA9])
        let frame = ShareFrame(258, .offer(8_589_934_592, "é"))
        #expect(try ShareFrame(wire: offer) == frame)
        #expect(offer == frame.wire)
        let cases: [ShareFrame.Body] = [
            .text("🌻"), .offer(0, "Empty"), .accept, .decline, .chunk(0, Data(repeating: 1, count: 65_536)),
            .finish(Data(repeating: 0, count: 32)), .committed, .cancelSender, .cancelReceiver, .progress(524_288)
        ]
        for (index, body) in cases.enumerated() {
            let outgoing = ShareFrame(1, body)
            #expect(outgoing.wire[1] == index + 1)
            #expect(try ShareFrame(wire: outgoing.wire) == outgoing)
            #expect(throws: WireError.self) { try ShareFrame(wire: outgoing.wire.dropLast()) }
        }
    }

    @Test func invalidFieldsAndTrailingBytesAreRejected() {
        let bad: [ShareFrame.Body] = [
            .text(""), .text("one\0two"), .text(String(repeating: "a", count: 32_769)),
            .offer(8_589_934_593, "test"), .chunk(0, Data()), .chunk(.max, Data([1])),
            .progress(0), .progress(.max), .finish(Data(repeating: 0, count: 33))
        ]
        for body in bad {
            #expect(throws: WireError.self) { try ShareFrame(wire: ShareFrame(1, body).wire) }
        }
        for name in ["", ".", "..", " ", "a ", "a/b", "a:b", "a\\b", "a\u{202E}b", "a\nb", "a\0b",
                     String(repeating: "é", count: 128)] {
            #expect(throws: WireError.self) { try ShareFrame(wire: ShareFrame(1, .offer(0, name)).wire) }
        }
        var bytes = ShareFrame(1, .text("a")).wire
        bytes[14] = 255
        #expect(throws: WireError.self) { try ShareFrame(wire: bytes) }
        bytes[1] = 3
        #expect(throws: WireError.self) { try ShareFrame(wire: bytes) }
        #expect(throws: WireError.self) { try ShareFrame(wire: ShareFrame(0, .accept).wire) }
    }
}
