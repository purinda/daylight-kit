import DaylightInput
import DaylightWire
import Foundation

/// Why a host declined a ``LaunchRequest``. It then closes the connection.
public enum LaunchRefusal: UInt8, Error, Equatable, Sendable, CaseIterable {
    /// The host doesn't know this version of the control protocol.
    case unsupportedVersion = 1
    /// The Mac's owner has turned off this device's access.
    case blocked = 2
    /// Another device is using the Mac.
    case busy = 3
    /// The host cannot send the size or rate asked for.
    case invalidRequest = 4
    /// The host cannot start a desktop now.
    case unavailable = 5
}

/// Why either end ended a direct desktop.
public enum EndReason: UInt8, Error, Equatable, Sendable, CaseIterable {
    /// This device stopped, or the connection closed.
    case disconnected = 1
    /// The Mac's owner ended it.
    case endedByHost = 2
    /// The Mac's owner changed what this device may do.
    case revoked = 3
    /// The Mac stopped hosting or went to sleep.
    case hostStopped = 4
    /// Pictures or sound could not go on.
    case mediaFailed = 5
    /// One end sent something the other could not read.
    case protocolError = 6
    /// One end heard nothing from the other for too long.
    case timedOut = 7
}

/// Why a control message could not be sent or read.
enum ControlMessageError: Error, Equatable, Sendable {
    /// Not something a host sends.
    case malformed
    /// The length is not one that kind of message can have.
    case oversized
}

/// The control stream's framing: one byte for the kind of message and three
/// for its payload's length, big-endian, then the payload. The length is
/// checked against the kind before any of the payload is read.
enum ControlFrame {
    static let headerSize = 4

    enum Kind: UInt8, Sendable, CaseIterable {
        case launch = 0x01
        case launched = 0x02
        case refused = 0x03
        case play = 0x04
        case input = 0x10
        case media = 0x20
        case ping = 0x30
        case pong = 0x31
        case end = 0x7F
    }

    /// The most bytes one media message carries.
    static let longestMedia = 1024

    static func frame(_ kind: Kind, _ payload: Data) -> Data {
        var writer = ByteWriter(capacity: headerSize + payload.count)
        // A payload is at most 1024 bytes, so its length leaves the top byte
        // free for the kind.
        writer.appendBigEndian(UInt32(kind.rawValue) << 24 | UInt32(payload.count))
        writer.append(payload)
        return writer.data
    }
}

/// A message this device sends the host on the control stream.
enum ClientMessage: Equatable, Sendable {
    /// Asks for a desktop. The first message on the stream.
    case launch(LaunchRequest)
    /// This device is ready for pictures. The host captures nothing before.
    case play
    /// The pointer or a key. The host drops it before the first picture.
    case input(InputMessage)
    /// Feedback on the media, which only the media code reads: 1 to 1024
    /// bytes.
    case media(Data)
    /// Asks the host to send the same number back.
    case ping(UInt64)
    /// Answers the host's ping.
    case pong(UInt64)
    /// This device is leaving. The last message on the stream.
    case end(EndReason)

    /// The message as it goes on the stream. Only media can fail, if it is
    /// empty or too long for one message.
    func frame() throws(ControlMessageError) -> Data {
        switch self {
        case .launch(let request): return ControlFrame.frame(.launch, request.wire)
        case .play: return ControlFrame.frame(.play, Data([0]))
        case .input(let message): return ControlFrame.frame(.input, message.bytes)
        case .media(let payload):
            guard (1...ControlFrame.longestMedia).contains(payload.count) else { throw .oversized }
            return ControlFrame.frame(.media, payload)
        case .ping(let number): return ControlFrame.frame(.ping, Self.bytes(number))
        case .pong(let number): return ControlFrame.frame(.pong, Self.bytes(number))
        case .end(let reason): return ControlFrame.frame(.end, Data([reason.rawValue]))
        }
    }

    private static func bytes(_ number: UInt64) -> Data {
        var writer = ByteWriter(capacity: 8)
        writer.appendBigEndian(number)
        return writer.data
    }
}

/// A message the host sends this device on the control stream.
enum HostMessage: Equatable, Sendable {
    /// The desktop the host will send. Answers a launch.
    case launched(LaunchReply)
    /// The host declined the launch.
    case refused(LaunchRefusal)
    /// Something about the media, which only the media code reads.
    case media(Data)
    /// Asks this device to send the same number back.
    case ping(UInt64)
    /// Answers this device's ping.
    case pong(UInt64)
    /// The host ended the desktop.
    case end(EndReason)

    /// The first four bytes of a message: what it is, and how much follows.
    struct Header: Equatable, Sendable {
        let kind: ControlFrame.Kind
        let length: Int

        /// Reads a header, refusing any that no host sends: an unknown kind,
        /// one only a client sends, or a length that kind can't have. What
        /// passes promises at most 1024 more bytes.
        init(_ bytes: Data) throws(ControlMessageError) {
            var reader = ByteReader(bytes)
            let word: UInt32
            do {
                word = try reader.readBigEndian(UInt32.self)
                try reader.finish()
            } catch { throw .malformed }
            guard let kind = ControlFrame.Kind(rawValue: UInt8(word >> 24)), let lengths = Self.lengths(of: kind) else {
                throw .malformed
            }
            length = Int(word & 0xFF_FFFF)
            guard lengths.contains(length) else { throw .oversized }
            self.kind = kind
        }

        /// The payload lengths of each kind a host sends. Nil for the rest.
        private static func lengths(of kind: ControlFrame.Kind) -> ClosedRange<Int>? {
            switch kind {
            case .launched: LaunchReply.size...LaunchReply.size
            case .refused, .end: 1...1
            case .media: 1...ControlFrame.longestMedia
            case .ping, .pong: 8...8
            case .launch, .play, .input: nil
            }
        }
    }

    /// Reads the payload that followed `header`.
    init(_ header: Header, payload: Data) throws(ControlMessageError) {
        guard payload.count == header.length else { throw .malformed }
        var reader = ByteReader(payload)
        do {
            switch header.kind {
            case .launched: self = .launched(try LaunchReply(wire: payload))
            case .refused:
                guard let refusal = LaunchRefusal(rawValue: try reader.readByte()) else { throw WireError.malformed }
                self = .refused(refusal)
            case .media: self = .media(Data(payload))
            case .ping: self = .ping(try reader.readBigEndian(UInt64.self))
            case .pong: self = .pong(try reader.readBigEndian(UInt64.self))
            case .end:
                guard let reason = EndReason(rawValue: try reader.readByte()) else { throw WireError.malformed }
                self = .end(reason)
            case .launch, .play, .input: throw WireError.malformed
            }
        } catch {
            throw .malformed
        }
    }
}
