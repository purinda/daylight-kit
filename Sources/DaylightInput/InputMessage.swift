import DaylightWire
import Foundation

/// One input message for a Daylight host, in the form the host's input
/// decoder reads it from the control stream. The session encrypts and
/// frames it; this is only what goes inside.
///
/// Every message starts with its length, then says what it carries:
///
/// - 4 bytes: the length of the rest of the message, big-endian.
/// - 4 bytes: what the message carries, little-endian. The host reads this
///   field least significant byte first, unlike every other field.
/// - The fields, with integers big-endian, or the text to type.
///
/// The host's decoder drops a message unless every field is one it
/// allows, so each way of making one either makes a message the decoder
/// accepts or throws. The host can still ignore a message it accepts, as
/// each way of making one says.
public struct InputMessage: Sendable, Hashable {
    /// The message, ready for the control stream.
    public let bytes: Data

    /// What a message carries, as the host tells them apart.
    enum Contents: UInt32 {
        case keyPressed = 0x03
        case keyReleased = 0x04
        case pointerPosition = 0x05
        case pointerMovement = 0x07
        case buttonPressed = 0x08
        case buttonReleased = 0x09
        case verticalScroll = 0x0A
        case text = 0x17
        case horizontalScroll = 0x5500_0001
    }

    /// A message carrying `contents`, with the fields that `write` adds.
    init(_ contents: Contents, _ write: (inout ByteWriter) -> Void) {
        var fields = ByteWriter(capacity: 10)
        write(&fields)
        var message = ByteWriter(capacity: 8 + fields.data.count)
        message.appendBigEndian(UInt32(4 + fields.data.count))
        message.appendLittleEndian(contents.rawValue)
        message.append(fields.data)
        bytes = message.data
    }
}

/// Why an input message could not be made. Nothing is sent for it.
public enum InputMessageError: Error, Equatable, Sendable {
    /// A position lies outside its area, or the area is narrower or shorter
    /// than 2 or wider or taller than 32768.
    case outOfRange
    /// A movement of zero. The host refuses one.
    case zero
    /// A key the host cannot press on a Mac, by its HID usage.
    case unsupportedKey(Int)
    /// Text with a character the host does not type. The error leaves the
    /// character out, as it may be from a password.
    case unsupportedText
}
