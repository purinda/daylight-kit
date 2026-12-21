@testable import DaylightDirect
import DaylightInput
import Foundation
import Testing

/// Messages on the control stream, both ways.
struct ControlMessageTests {
    private static let launched: [UInt8] = [1, 0, 3, 0x05, 0, 0x02, 0xD0, 0, 30, 0, 0, 0x27, 0x10, 0, 0, 0x4E, 0x20, 0]

    /// Reads one whole message as the stream delivers it: the header, then
    /// the payload it announces.
    private func read(_ bytes: [UInt8]) -> Result<HostMessage, ControlMessageError> {
        do throws(ControlMessageError) {
            let header = try HostMessage.Header(Data(bytes.prefix(4)))
            return .success(try HostMessage(header, payload: Data(bytes.dropFirst(4))))
        } catch { return .failure(error) }
    }

    @Test func framesEachMessageTheHostReads() throws {
        let request = try #require(LaunchRequest(width: 1280, height: 720, frameRate: 60, allowsHEVC: false,
                                                 audio: false, startBitrate: 10_000, maximumBitrate: 10_000,
                                                 sharing: []))
        #expect(try ClientMessage.launch(request).frame() == Data([
            0x01, 0, 0, 18, 1, 0, 0x05, 0, 0x02, 0xD0, 0, 60, 0, 0, 0x27, 0x10, 0, 0, 0x27, 0x10, 0, 0,
        ]))
        #expect(try ClientMessage.play.frame() == Data([0x04, 0, 0, 1, 0]))
        // A pressed, as the host's own input test sends it.
        let key = try InputMessage.key(0x04, pressed: true)
        #expect(try ClientMessage.input(key).frame()
                == Data([0x10, 0, 0, 14, 0, 0, 0, 10, 3, 0, 0, 0, 0, 0x41, 0x80, 0, 0, 0]))
        #expect(try ClientMessage.media(Data([1, 2, 3])).frame() == Data([0x20, 0, 0, 3, 1, 2, 3]))
        #expect(try ClientMessage.ping(0x0102_0304_0506_0708).frame() == Data([0x30, 0, 0, 8, 1, 2, 3, 4, 5, 6, 7, 8]))
        #expect(try ClientMessage.pong(.max).frame() == Data([0x31, 0, 0, 8] + Array(repeating: 0xFF, count: 8)))
        for (reason, byte) in Self.reasons {
            #expect(try ClientMessage.end(reason).frame() == Data([0x7F, 0, 0, 1, byte]))
        }
    }

    @Test func framesTheLongestInputAndMediaTheHostTakes() throws {
        let text = try #require(try InputMessage.text(String(repeating: "a", count: 248)).first)
        let input = try ClientMessage.input(text).frame()
        #expect(input.count == 260 && input.prefix(4) == Data([0x10, 0, 1, 0]))
        let media = try ClientMessage.media(Data(repeating: 5, count: 1024)).frame()
        #expect(media == Data([0x20, 0, 4, 0]) + Data(repeating: 5, count: 1024))
        // A slice is framed from its own start.
        #expect(try ClientMessage.media(Data([9, 8, 7]).dropFirst()).frame() == Data([0x20, 0, 0, 2, 8, 7]))
        for count in [0, 1025] {
            #expect(throws: ControlMessageError.oversized) { try ClientMessage.media(Data(count: count)).frame() }
        }
    }

    private static let reasons: [(EndReason, UInt8)] = [
        (.disconnected, 1), (.endedByHost, 2), (.revoked, 3), (.hostStopped, 4), (.mediaFailed, 5),
        (.protocolError, 6), (.timedOut, 7),
    ]
    private static let refusals: [(LaunchRefusal, UInt8)] = [
        (.unsupportedVersion, 1), (.blocked, 2), (.busy, 3), (.invalidRequest, 4), (.unavailable, 5),
    ]

    @Test func readsEachMessageAHostSends() throws {
        let reply = try LaunchReply(wire: Data(Self.launched))
        #expect(reply.width == 1280 && reply.height == 720)
        #expect(read([0x02, 0, 0, 18] + Self.launched) == .success(.launched(reply)))
        #expect(read([0x20, 0, 0, 2, 1, 3]) == .success(.media(Data([1, 3]))))
        #expect(read([0x20, 0, 4, 0] + Array(repeating: 6, count: 1024))
                == .success(.media(Data(repeating: 6, count: 1024))))
        #expect(read([0x30, 0, 0, 8, 1, 2, 3, 4, 5, 6, 7, 8]) == .success(.ping(0x0102_0304_0506_0708)))
        #expect(read([0x31, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 9]) == .success(.pong(9)))
        // Every refusal and ending there is, and no other.
        #expect(Self.refusals.count == LaunchRefusal.allCases.count && Self.reasons.count == EndReason.allCases.count)
        for byte in UInt8.min...UInt8.max {
            let refusal = Self.refusals.first { $0.1 == byte }?.0, reason = Self.reasons.first { $0.1 == byte }?.0
            #expect(read([0x03, 0, 0, 1, byte])
                    == refusal.map { .success(.refused($0)) } ?? .failure(.malformed))
            #expect(read([0x7F, 0, 0, 1, byte]) == reason.map { .success(.end($0)) } ?? .failure(.malformed))
        }
    }

    @Test func refusesAHeaderNoHostSendsBeforeReadingFurther() throws {
        /// The payload lengths of each kind of message a host sends.
        let lengths: [UInt8: ClosedRange<Int>] = [
            0x02: 18...18, 0x03: 1...1, 0x20: 1...1024, 0x30: 8...8, 0x31: 8...8, 0x7F: 1...1,
        ]
        let sizes = Array(0...20) + [255, 256, 257, 1023, 1024, 1025, 1026, 65_536, 65_537, 65_544, 0xFF_FFFF]
        for kind in UInt8.min...UInt8.max {
            for size in sizes {
                let bytes = Data([kind, UInt8(size >> 16), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)])
                let header: Result<Int, ControlMessageError>
                do throws(ControlMessageError) {
                    let read = try HostMessage.Header(bytes)
                    #expect(read.kind.rawValue == kind)
                    header = .success(read.length)
                } catch { header = .failure(error) }
                let expected: Result<Int, ControlMessageError> = switch lengths[kind] {
                case nil: .failure(.malformed)
                case let allowed?: allowed.contains(size) ? .success(size) : .failure(.oversized)
                }
                if header != expected { Issue.record("kind \(kind), \(size) bytes") }
            }
        }
        // Three bytes, or five, are not a header.
        #expect(throws: ControlMessageError.malformed) { try HostMessage.Header(Data([0x20, 0, 0])) }
        #expect(throws: ControlMessageError.malformed) { try HostMessage.Header(Data([0x20, 0, 0, 1, 1])) }
    }

    @Test func refusesAPayloadThatIsNotWhatItsHeaderPromised() throws {
        for (kind, length) in [(0x02, 18), (0x03, 1), (0x20, 2), (0x30, 8), (0x31, 8), (0x7F, 1)] as [(UInt8, UInt8)] {
            let header = try HostMessage.Header(Data([kind, 0, 0, length]))
            for wrong in [Int(length) - 1, Int(length) + 1] {
                #expect(throws: ControlMessageError.malformed) {
                    try HostMessage(header, payload: Data(repeating: 1, count: wrong))
                }
            }
        }
        // A reply with a field no host sends: an odd width.
        var odd = Self.launched
        odd[4] = 1
        #expect(read([0x02, 0, 0, 18] + odd) == .failure(.malformed))
    }
}
