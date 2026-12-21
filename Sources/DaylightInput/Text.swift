import Foundation

extension InputMessage {
    /// The most bytes of UTF-8 the host takes in one text message.
    static let longestText = 248

    /// Types `text` on the Mac, and returns the messages to send, in order.
    /// Empty text needs none.
    ///
    /// The Mac types each character exactly as given, whatever its keyboard
    /// layout, and even if no key types it. This assumes that no modifier
    /// key is held: with one held, the host presses each character's key
    /// instead, as ``press(keyFor:modifiers:)`` has it do.
    ///
    /// Return, Tab, Escape, Delete and the arrows are keys, not text, so
    /// send them with ``press(_:modifiers:)``. Text with any control
    /// character, a line break included, or with U+F700 to U+F7FF, which
    /// AppKit uses for keys, throws ``InputMessageError/unsupportedText``.
    /// So does a single character longer than 248 bytes of UTF-8, the most
    /// one message carries. Then nothing should be sent: no message is
    /// returned for the characters before it.
    ///
    /// Longer text is split between characters, never inside one. Hosts up
    /// to version 1.3.0 ignore text, and none of them takes the direct
    /// connections this kit makes.
    public static func text(_ text: String) throws(InputMessageError) -> [InputMessage] {
        var messages: [InputMessage] = []
        var next: [UInt8] = []
        for character in text {
            let bytes = Array(character.utf8)
            guard bytes.count <= longestText, character.unicodeScalars.allSatisfy(isText) else {
                throw .unsupportedText
            }
            if next.count + bytes.count > longestText {
                messages.append(typing(next))
                next.removeAll()
            }
            next += bytes
        }
        if !next.isEmpty { messages.append(typing(next)) }
        return messages
    }

    /// The message that types `characters`, 1 to 248 bytes of UTF-8 the
    /// host accepts.
    private static func typing(_ characters: [UInt8]) -> InputMessage {
        InputMessage(.text) { $0.append(characters) }
    }

    /// Whether the host takes `scalar` as text: it is not a control
    /// character, nor one of the code points AppKit uses for keys.
    private static func isText(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory != .control && !(0xF700...0xF7FF).contains(scalar.value)
    }
}
