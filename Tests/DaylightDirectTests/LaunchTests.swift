@testable import DaylightDirect
import Foundation
import Testing

/// Asking for a desktop, and reading what the host will send.
struct LaunchTests {
    #if DAYLIGHT_REFERENCE_STREAM
    private static let version: UInt8 = 0xf2
    #else
    private static let version: UInt8 = 1
    #endif

    private func request(width: Int = 2560, height: Int = 1440, frameRate: Int = 60, allowsHEVC: Bool = true,
                         audio: Bool = true, startBitrate: Int = 40_000, maximumBitrate: Int = 60_000,
                         sharing: SharingDirections = [.sendText, .receiveFiles]) -> LaunchRequest? {
        LaunchRequest(width: width, height: height, frameRate: frameRate, allowsHEVC: allowsHEVC, audio: audio,
                      startBitrate: startBitrate, maximumBitrate: maximumBitrate, sharing: sharing)
    }

    /// 2560 by 1440 at 60, HEVC and sound, 40 to 60 Mb/s, sending text and
    /// receiving files.
    private static let requestWire: [UInt8] = [
        version, 6, 0x0A, 0x00, 0x05, 0xA0, 0, 60, 0, 0, 0x9C, 0x40, 0, 0, 0xEA, 0x60, 9, 0,
    ]

    /// 3840 by 2160 at 60, HEVC without sound, 60 to 80 Mb/s, input allowed,
    /// text both ways.
    private static let replyWire: [UInt8] = [
        version, 1, 1, 0x0F, 0x00, 0x08, 0x70, 0, 60, 0, 0, 0xEA, 0x60, 0, 1, 0x38, 0x80, 3,
    ]

    @Test func laysOutTheRequestTheHostReads() throws {
        #expect(request()?.wire == Data(Self.requestWire))
        // Each choice by itself.
        let plain = try #require(request(allowsHEVC: false, audio: false, sharing: []))
        #expect(plain.wire[1] == 0 && plain.wire[16] == 0)
        #expect(request(audio: false)?.wire[1] == 2)
        #expect(request(allowsHEVC: false)?.wire[1] == 4)
        for (direction, bit) in [(SharingDirections.sendText, 1), (.receiveText, 2), (.sendFiles, 4),
                                 (.receiveFiles, 8), (.all, 15)] as [(SharingDirections, UInt8)] {
            #expect(request(sharing: direction)?.wire[16] == bit)
        }
        // Bits that name no direction are never sent.
        #expect(request(sharing: SharingDirections(rawValue: 0xF1))?.wire[16] == 1)
        // The ends of every range.
        #expect(request(width: 4096, height: 2, frameRate: 240, startBitrate: 1_000, maximumBitrate: 150_000)?.wire
                == Data([Self.version, 6, 0x10, 0, 0, 2, 0, 240, 0, 0, 0x03, 0xE8, 0, 2, 0x49, 0xF0, 9, 0]))
    }

    @Test func refusesToAskForWhatNoHostSends() {
        #expect(request(width: 2, height: 4096, frameRate: 1, startBitrate: 150_000, maximumBitrate: 150_000) != nil)
        for side in [Int.min, -2, 0, 1, 3, 4095, 4097, 4098, 65_538, .max] {
            #expect(request(width: side) == nil, "\(side) wide")
            #expect(request(height: side) == nil, "\(side) high")
        }
        for rate in [-1, 0, 241, 65_596] { #expect(request(frameRate: rate) == nil, "\(rate) a second") }
        for (start, maximum) in [(999, 60_000), (0, 999), (60_001, 60_000), (150_001, 150_001), (40_000, 150_001)] {
            #expect(request(startBitrate: start, maximumBitrate: maximum) == nil, "\(start) to \(maximum)")
        }
    }

    @Test func readsTheDesktopTheHostCommittedTo() throws {
        let reply = try LaunchReply(wire: Data(Self.replyWire))
        #expect(reply.width == 3840 && reply.height == 2160 && reply.frameRate == 60)
        #expect(reply.codec == .hevc && !reply.audio && reply.inputAllowed)
        #expect(reply.startBitrate == 60_000 && reply.maximumBitrate == 80_000)
        #expect(reply.sharing == [.sendText, .receiveText])
        var other = Self.replyWire
        other[1] = 0
        other[2] = 2
        other[17] = 12
        let second = try LaunchReply(wire: Data(other))
        #expect(second.codec == .h264 && second.audio && !second.inputAllowed)
        #expect(second.sharing == [.sendFiles, .receiveFiles])
        // A slice reads from its own start.
        #expect(try LaunchReply(wire: Data([7] + Self.replyWire).dropFirst()) == reply)
    }

    @Test func refusesAReplyOfAnyOtherLength() {
        for size in 0...40 where size != 18 {
            let bytes = Array((Self.replyWire + Array(repeating: 0, count: 22)).prefix(size))
            #expect(throws: ControlMessageError.malformed) { try LaunchReply(wire: Data(bytes)) }
        }
    }

    /// Whether a host could have sent `bytes` as its reply: the host's rules
    /// in the tests' own words, from the fields' places alone.
    private func possible(_ bytes: [UInt8]) -> Bool {
        func number(_ places: ClosedRange<Int>) -> Int { bytes[places].reduce(0) { $0 * 256 + Int($1) } }
        let sides = [number(3...4), number(5...6)], first = number(9...12), highest = number(13...16)
        return bytes[0] == Self.version && bytes[1] < 2 && bytes[2] < 4 && bytes[17] < 16
            && sides.allSatisfy { $0 >= 2 && $0 <= 4096 && $0 % 2 == 0 }
            && number(7...8) >= 1 && number(7...8) <= 240
            && first >= 1_000 && first <= highest && highest <= 150_000
    }

    @Test func refusesEveryFieldAHostNeverSends() {
        var refused = 0
        for index in Self.replyWire.indices {
            for value in UInt8.min...UInt8.max {
                var bytes = Self.replyWire
                bytes[index] = value
                let read = (try? LaunchReply(wire: Data(bytes))) != nil
                if read != possible(bytes) { Issue.record("byte \(index) as \(value)") }
                if !read { refused += 1 }
            }
        }
        // Most changes make a reply no host sends, and some do not.
        #expect(refused > 2_000 && refused < 18 * 256)
        // The end of each range, which no single byte reaches.
        for (index, bytes) in [(3, [0x10, 0]), (3, [0, 2]), (3, [0x10, 2]), (3, [0, 0]), (5, [0x10, 0]), (5, [0x10, 2]),
                               (5, [0, 0]), (7, [0, 0]), (7, [0, 1]), (9, [0, 0, 0x03, 0xE8]), (9, [0, 0, 0x03, 0xE7]),
                               (13, [0, 2, 0x49, 0xF0]), (13, [0, 2, 0x49, 0xF1]), (13, [0, 0, 0xEA, 0x60]),
                               (13, [0, 0, 0xEA, 0x5F])] as [(Int, [UInt8])] {
            var changed = Self.replyWire
            changed.replaceSubrange(index..<index + bytes.count, with: bytes)
            #expect(((try? LaunchReply(wire: Data(changed))) != nil) == possible(changed), "\(bytes) at \(index)")
        }
    }
}
