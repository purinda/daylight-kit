import DaylightDirect
import DaylightWire
import Foundation

/// Turns video packets, in whatever order they come, into whole pictures in
/// the order they were taken.
///
/// Only the three newest pictures are kept while their packets come, so a
/// Mac can make a device hold no more than twelve blocks, 14 MB, and one
/// picture more while it is put together. A picture needs the one before
/// it, so once one is lost the rest are useless until a keyframe, which is
/// passed on as soon as it is whole.
struct PictureStream {
    /// How many of the newest pictures can still be completed.
    private static let window: UInt32 = 3

    #if DAYLIGHT_SESSION_DIAGNOSTICS
    var fragmentTrace: RecoveryFragmentTrace?
    #endif

    private let codec: VideoCodec
    /// The pictures still wanted, by number.
    private(set) var arriving: [UInt32: ArrivingPicture] = [:]
    /// The newest picture that any packet was part of.
    private(set) var newest: UInt32?
    /// The last picture passed on.
    private var last: UInt32?
    /// Nothing more can be shown until a keyframe comes.
    private(set) var needsKeyframe = true
    /// Packets rebuilt from parity so far.
    private(set) var rebuiltPackets = 0
    /// Pictures so far that were lost, or came too late, between two that
    /// were passed on.
    private(set) var skippedPictures = 0

    init(codec: VideoCodec) {
        self.codec = codec
    }

    /// Takes one packet, and returns the pictures that are now ready. Fails
    /// if the packet can't be read or doesn't fit its picture, which is then
    /// given up.
    mutating func receive(_ bytes: Data) throws(WireError) -> [EncodedPicture] {
        let packet = try VideoPacket(bytes)
        guard admit(packet.picture) else {
            #if DAYLIGHT_SESSION_DIAGNOSTICS
            fragmentTrace?.observe(packet, .late)
            #endif
            return []
        }
        do throws(WireError) {
            rebuiltPackets += try arriving[packet.picture, default: ArrivingPicture(for: packet)].insert(packet, codec)
        } catch {
            #if DAYLIGHT_SESSION_DIAGNOSTICS
            fragmentTrace?.observe(packet, .rejected)
            #endif
            arriving[packet.picture] = nil
            throw error
        }
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        fragmentTrace?.observe(packet, .accepted, assembledKeyframe: arriving[packet.picture]?.whole?.isKeyframe)
        #endif
        return ready(after: packet.picture)
    }

    /// Whether `picture` may still be shown. One newer than any before ends
    /// the wait for those it leaves behind.
    private mutating func admit(_ picture: UInt32) -> Bool {
        if let last, !picture.isNewer(than: last) { return false }
        if let newest, !picture.isNewer(than: newest) { return newest &- picture < Self.window }
        newest = picture
        // However far ahead it is, only those just before it are kept.
        arriving = arriving.filter { picture &- $0.key < Self.window }
        // The one after the last can't come any more.
        if let last, picture &- last > Self.window { needsKeyframe = true }
        return true
    }

    private mutating func ready(after picture: UInt32) -> [EncodedPicture] {
        var ready: [EncodedPicture] = []
        if let whole = arriving[picture]?.whole, whole.isKeyframe { ready.append(pass(whole)) }
        while !needsKeyframe, let last, let whole = arriving[last &+ 1]?.whole { ready.append(pass(whole)) }
        return ready
    }

    private mutating func pass(_ picture: EncodedPicture) -> EncodedPicture {
        if let last { skippedPictures += Int(picture.number &- last) - 1 }
        last = picture.number
        needsKeyframe = false
        arriving = arriving.filter { $0.key.isNewer(than: picture.number) }
        return picture
    }
}

extension UInt32 {
    /// Whether this comes after `other` on a counter that wraps: that is,
    /// within the half of its range that follows.
    func isNewer(than other: UInt32) -> Bool {
        Int32(bitPattern: self &- other) > 0
    }
}
