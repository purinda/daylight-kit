import DaylightWire
import Foundation

// A generated-scene test must never start a normal desktop. Both ends
// check this byte before capture. No fallback is permitted.
#if DAYLIGHT_REFERENCE_STREAM
extension LaunchRequest {
    public static let referenceControlVersion: UInt8 = 0xf2
}
let controlVersion = LaunchRequest.referenceControlVersion
#else
let controlVersion: UInt8 = 1
#endif

/// How the Mac's pictures are compressed.
public enum VideoCodec: UInt8, Sendable, Hashable, CaseIterable {
    case h264 = 0
    case hevc = 1
}

/// What an endpoint may share. Each endpoint advertises its own directions.
public struct SharingDirections: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    /// The directions whose bits are set in `rawValue`.
    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Send clipboard text.
    public static let sendText = SharingDirections(rawValue: 1 << 0)
    /// Receive clipboard text.
    public static let receiveText = SharingDirections(rawValue: 1 << 1)
    /// Send files.
    public static let sendFiles = SharingDirections(rawValue: 1 << 2)
    /// Receive files.
    public static let receiveFiles = SharingDirections(rawValue: 1 << 3)

    /// The four directions above. Other bits are never sent.
    public static let all: SharingDirections = [.sendText, .receiveText, .sendFiles, .receiveFiles]

    /// A device may only send what the other end allows it to receive,
    /// and may only receive what the other end allows it to send.
    package func agreed(withHost host: Self) -> Self {
        var local: Self = []
        if host.contains(.receiveText) { local.insert(.sendText) }
        if host.contains(.sendText) { local.insert(.receiveText) }
        if host.contains(.receiveFiles) { local.insert(.sendFiles) }
        if host.contains(.sendFiles) { local.insert(.receiveFiles) }
        return intersection(local)
    }
}

/// The pictures a host can send: their size in pixels, their rate and their
/// bitrate. A host refuses a size or rate outside these.
public enum VideoLimits {
    /// The width or height in pixels. Both must also be even.
    public static let side = 2...4096
    /// Pictures a second.
    public static let frameRate = 1...240
    /// Kilobits a second.
    public static let bitrate = 1_000...150_000

    static func allow(width: Int, height: Int, frameRate: Int, startBitrate: Int, maximumBitrate: Int) -> Bool {
        side.contains(width) && side.contains(height) && width.isMultiple(of: 2) && height.isMultiple(of: 2)
            && Self.frameRate.contains(frameRate) && bitrate.contains(startBitrate)
            && bitrate.contains(maximumBitrate) && startBitrate <= maximumBitrate
    }
}

/// The desktop this device asks a host for over a direct connection.
///
///     0        version (1)
///     1        bits: 2 allows HEVC, 4 asks for sound
///     2..<4    width
///     4..<6    height
///     6..<8    pictures a second
///     8..<12   first bitrate, in kilobits a second
///     12..<16  highest bitrate, in kilobits a second
///     16       sharing directions
///     17       zero
///
/// Integers are big-endian. Bit 1 of byte 1 asks to resume a desktop, but a
/// host starts every direct one afresh whatever it says, so the kit leaves
/// it clear.
public struct LaunchRequest: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let frameRate: Int
    /// This device can decode HEVC in hardware and its owner allows it. The
    /// host uses H.264 otherwise, or if it cannot encode HEVC itself.
    public let allowsHEVC: Bool
    /// Asks for the Mac's sound, which the host sends if it lets this
    /// device hear it.
    public let audio: Bool
    /// The bitrate to start at, in kilobits a second.
    public let startBitrate: Int
    /// The bitrate the host never goes above, in kilobits a second.
    public let maximumBitrate: Int
    /// What this device wants to share. The host only learns whether to
    /// offer sharing at all: see ``LaunchReply/sharing``.
    public let sharing: SharingDirections

    /// Nil unless the size, rate and bitrates are within ``VideoLimits``,
    /// the width and height are even, and the first bitrate is no higher
    /// than the highest.
    public init?(width: Int, height: Int, frameRate: Int, allowsHEVC: Bool, audio: Bool,
                 startBitrate: Int, maximumBitrate: Int, sharing: SharingDirections) {
        guard VideoLimits.allow(width: width, height: height, frameRate: frameRate,
                                startBitrate: startBitrate, maximumBitrate: maximumBitrate) else { return nil }
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.allowsHEVC = allowsHEVC
        self.audio = audio
        self.startBitrate = startBitrate
        self.maximumBitrate = maximumBitrate
        self.sharing = sharing.intersection(.all)
    }

    /// The request as the host reads it. Every field fits, as `init` checks.
    var wire: Data {
        var writer = ByteWriter(capacity: 18)
        writer.append(controlVersion)
        writer.append((allowsHEVC ? 2 : 0) | (audio ? 4 : 0))
        writer.appendBigEndian(UInt16(width))
        writer.appendBigEndian(UInt16(height))
        writer.appendBigEndian(UInt16(frameRate))
        writer.appendBigEndian(UInt32(startBitrate))
        writer.appendBigEndian(UInt32(maximumBitrate))
        writer.append(sharing.rawValue)
        writer.append(0)
        return writer.data
    }
}

/// The desktop a host committed to for one ``LaunchRequest``.
///
///     0        version (1)
///     1        codec
///     2        bits: 1 allows input, 2 sends sound
///     3..<5    width
///     5..<7    height
///     7..<9    pictures a second
///     9..<13   first bitrate, in kilobits a second
///     13..<17  highest bitrate, in kilobits a second
///     17       sharing directions
///
/// Integers are big-endian.
public struct LaunchReply: Equatable, Sendable {
    static let size = 18

    public let width: Int
    public let height: Int
    public let frameRate: Int
    public let codec: VideoCodec
    /// The host sends the Mac's sound.
    public let audio: Bool
    /// The bitrate the host starts at, in kilobits a second.
    public let startBitrate: Int
    /// The bitrate the host never goes above, in kilobits a second.
    public let maximumBitrate: Int
    /// The host takes this device's pointer and keys.
    public let inputAllowed: Bool
    /// What the host allows, from its own perspective. For the agreement
    /// from this device’s side, use ``DirectSession/sharing``.
    public let sharing: SharingDirections

    /// Reads a reply, refusing one with any field a host never sends.
    init(wire: Data) throws(ControlMessageError) {
        var reader = ByteReader(wire)
        do {
            guard try reader.readByte() == controlVersion,
                  let codec = VideoCodec(rawValue: try reader.readByte()) else { throw WireError.malformed }
            let bits = try reader.readByte()
            width = Int(try reader.readBigEndian(UInt16.self))
            height = Int(try reader.readBigEndian(UInt16.self))
            frameRate = Int(try reader.readBigEndian(UInt16.self))
            startBitrate = Int(try reader.readBigEndian(UInt32.self))
            maximumBitrate = Int(try reader.readBigEndian(UInt32.self))
            sharing = SharingDirections(rawValue: try reader.readByte())
            try reader.finish()
            self.codec = codec
            inputAllowed = bits & 1 != 0
            audio = bits & 2 != 0
            guard bits & ~3 == 0, sharing.isSubset(of: .all),
                  VideoLimits.allow(width: width, height: height, frameRate: frameRate, startBitrate: startBitrate,
                                    maximumBitrate: maximumBitrate) else { throw WireError.malformed }
        } catch {
            throw .malformed
        }
    }
}
