import DaylightWire
import Foundation

/// One packet of a Mac's sound: 5 ms of it, or repair for four of those.
///
///     0        0x80
///     1        0x61 for sound, 0x7F for repair
///     2..<4    sequence
///     4..<8    when the sound was taken, in milliseconds
///     8..<12   zero
///
/// Sound goes on with a payload of 128 bytes: an Opus packet, and then as
/// many bytes of padding as each of them says. Repair goes on with
///
///     12       which of the block's two it is, 0 or 1
///     13       0x61
///     14..<16  the sequence of the block's first packet
///     16..<20  when that was taken
///     20..<24  zero
///     24...    128 bytes of repair: see ``SoundBlock``
///
/// Integers are big-endian, and sequences wrap. Four packets of sound make a
/// block, whose first sequence is divisible by four. The block's repair
/// follows it and borrows the sequences of the next two packets of sound.
enum SoundPacket: Equatable {
    case sound(sequence: UInt16, payload: Data)
    case repair(index: Int, block: UInt16, bytes: Data)

    /// The bytes of a payload, and of repair.
    static let payloadSize = 128

    private static let headerSize = 12
    private static let repairHeaderSize = 24

    #if DAYLIGHT_SESSION_DIAGNOSTICS && DAYLIGHT_REFERENCE_STREAM
    // Device reference sessions use a dedicated launch version on both
    // routes. They have no simulator runner to set environment variables.
    private static let acceptsCompact = true
    #elseif DAYLIGHT_SESSION_DIAGNOSTICS
    private static let acceptsCompact = ProcessInfo.processInfo.environment["DAYLIGHT_BENCHMARK"] == "1"
    #endif

    /// Fails for a packet that no Mac sends.
    init(_ packet: Data) throws(WireError) {
        guard packet.count > Self.headerSize else { throw .truncated }
        let (mark, kind, sequence) = packet.withUnsafeBytes { ($0[0], $0[1], $0.bigEndian(UInt16.self, at: 2)) }
        guard mark == 0x80 else { throw .malformed }
        switch kind {
        case 0x61:
            guard packet.count == Self.headerSize + Self.payloadSize else { throw .malformed }
            let payload = Data(packet.dropFirst(Self.headerSize))
            guard Self.opus(in: payload) != nil else { throw .malformed }
            self = .sound(sequence: sequence, payload: payload)
        #if DAYLIGHT_SESSION_DIAGNOSTICS
        case 0x62 where Self.acceptsCompact:
            // Benchmark hosts can switch whole blocks to unpadded
            // 5 ms stereo Opus, at most 64 kbps, without repair packets.
            // Restore the normal payload shape before entering the sound queue.
            let length = packet.count - Self.headerSize
            guard length <= 40 else { throw .malformed }
            let padding = Self.payloadSize - length
            var payload = Data(packet.dropFirst(Self.headerSize))
            payload.append(Data(repeating: UInt8(padding), count: padding))
            self = .sound(sequence: sequence, payload: payload)
        #endif
        case 0x7F:
            guard packet.count == Self.repairHeaderSize + Self.payloadSize else { throw .malformed }
            let (index, repaired, block) = packet.withUnsafeBytes {
                (Int($0[12]), $0[13], $0.bigEndian(UInt16.self, at: 14))
            }
            guard index < SoundBlock.repairs, repaired == 0x61, block % UInt16(SoundBlock.packets) == 0,
                  sequence == block &+ UInt16(SoundBlock.packets + index) else { throw .malformed }
            self = .repair(index: index, block: block, bytes: Data(packet.dropFirst(Self.repairHeaderSize)))
        default:
            throw .malformed
        }
    }

    /// The Opus packet in a payload, or nil if its padding isn't padding.
    static func opus(in payload: Data) -> Data? {
        guard payload.count == payloadSize, let last = payload.last, (1..<payloadSize).contains(Int(last)),
              payload.suffix(Int(last)).allSatisfy({ $0 == last }) else { return nil }
        return Data(payload.dropLast(Int(last)))
    }
}
