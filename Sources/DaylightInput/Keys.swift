import Foundation

/// The modifier keys held as a key goes down or up.
public struct KeyModifiers: OptionSet, Sendable, Hashable {
    /// The modifiers as a message's bits: 1 Shift, 2 Control, 4 Option and
    /// 8 Command. Other bits are never sent.
    public let rawValue: UInt8

    /// The modifiers whose bits are set in `rawValue`.
    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Shift.
    public static let shift = KeyModifiers(rawValue: 1 << 0)
    /// Control.
    public static let control = KeyModifiers(rawValue: 1 << 1)
    /// Option, which other keyboards call Alt.
    public static let option = KeyModifiers(rawValue: 1 << 2)
    /// Command, which other keyboards call the Windows or GUI key.
    public static let command = KeyModifiers(rawValue: 1 << 3)

    /// The four modifiers above.
    static let all: KeyModifiers = [.shift, .control, .option, .command]
}

extension InputMessage {
    /// Presses a key on the Mac, or releases it if `pressed` is false.
    ///
    /// `usage` is the key's USB HID usage on the keyboard page, which iOS
    /// gives as `UIKey.keyCode`. The host presses the key at the same place
    /// on the Mac's keyboard, so the character it types depends on the
    /// Mac's keyboard layout. A key the host cannot press throws
    /// ``InputMessageError/unsupportedKey(_:)``.
    ///
    /// `modifiers` are the modifier keys held at the time. The host adds
    /// them to the Mac's key event, with any modifier keys it holds down.
    /// The message also carries the extended bit for the keys Daylight's
    /// Mac client marks extended.
    ///
    /// The host ignores a second press of a key it holds, and a release of
    /// a key it does not hold.
    public static func key(_ usage: Int, pressed: Bool,
                           modifiers: KeyModifiers = []) throws(InputMessageError) -> InputMessage {
        guard let key = KeyCodes.key(forUsage: usage) else { throw .unsupportedKey(usage) }
        return InputMessage(pressed ? .keyPressed : .keyReleased) { fields in
            // A flag byte the Mac host does not use, sent clear.
            fields.append(0)
            // The key's code as a little-endian 16-bit field, with the top
            // bit set, as Daylight's clients send it.
            fields.append(key.code)
            fields.append(0x80)
            fields.append(modifiers.intersection(.all).rawValue | (key.extended ? KeyCodes.extended : 0))
            fields.appendZeros(2)
        }
    }

    /// Presses a key once on the Mac with `modifiers` held, as a real
    /// keyboard would, and returns the messages to send, in order. One call
    /// is one press, as from the desktop's key row.
    ///
    /// The key of each modifier goes down first, in the order Control,
    /// Option, Shift, Command. Then the key goes down and up, and the
    /// modifier keys go up in the reverse order. The modifier keys are the
    /// left-hand ones. Each message carries the modifiers held once it
    /// takes effect, so a modifier key's press carries its own modifier and
    /// its release does not.
    ///
    /// `usage` is the key's USB HID usage, as for
    /// ``key(_:pressed:modifiers:)``. A modifier key is not pressed twice:
    /// Left Shift with Shift is one press of Left Shift.
    ///
    /// This assumes that no modifier key is held as the press begins. A key
    /// the host cannot press throws ``InputMessageError/unsupportedKey(_:)``,
    /// and nothing is sent.
    public static func press(_ usage: Int, modifiers: KeyModifiers = []) throws(InputMessageError) -> [InputMessage] {
        let around = KeyCodes.keysForModifiers.filter { modifiers.contains($0.modifier) && $0.usage != usage }
        let held = around.reduce(into: KeyModifiers()) { $0.formUnion($1.modifier) }
        let own = KeyCodes.modifierOfKey[usage] ?? []
        return try holding(around, during: [key(usage, pressed: true, modifiers: held.union(own)),
                                            key(usage, pressed: false, modifiers: held)])
    }

    /// Presses the key that types `character` on the Mac once, with
    /// `modifiers` held, and returns the messages to send, in order.
    /// Command with `c` is the Mac's Command-C on any keyboard layout, as
    /// the host finds the key in the layout the Mac uses.
    ///
    /// The modifier keys go down and up around the character as they do for
    /// ``press(_:modifiers:)``, and as there, this assumes that none is held
    /// as the press begins.
    ///
    /// The host ignores a letter's case here, as a phone's keyboard
    /// capitalizes by itself, so only ``KeyModifiers/shift`` adds Shift to a
    /// letter. A character that no key types does nothing.
    ///
    /// With no modifiers this is ``text(_:)``, which types the character
    /// exactly, case included, even if no key types it. A character that is
    /// not text throws ``InputMessageError/unsupportedText``, as it does
    /// there: Return, Tab, Escape, Delete and the arrows are keys for
    /// ``press(_:modifiers:)``.
    public static func press(keyFor character: Character,
                             modifiers: KeyModifiers = []) throws(InputMessageError) -> [InputMessage] {
        try holding(KeyCodes.keysForModifiers.filter { modifiers.contains($0.modifier) },
                    during: text(String(character)))
    }

    /// `messages` with the modifier keys `keys` pressed before them, in
    /// order, and released after them in the reverse order. Each modifier
    /// key's message carries the modifiers held once it takes effect.
    private static func holding(_ keys: [(modifier: KeyModifiers, usage: Int)],
                                during messages: [InputMessage]) throws(InputMessageError) -> [InputMessage] {
        var held: KeyModifiers = []
        var pressed: [InputMessage] = [], released: [InputMessage] = []
        for (modifier, usage) in keys {
            released.append(try key(usage, pressed: false, modifiers: held))
            held.formUnion(modifier)
            pressed.append(try key(usage, pressed: true, modifiers: held))
        }
        return pressed + messages + released.reversed()
    }
}

/// The code the host expects for each key: a Windows virtual-key code,
/// which the host turns into the key at the same place on a Mac keyboard.
enum KeyCodes {
    /// A key's code, and whether it needs the extended bit to tell it from
    /// another key with the same code.
    struct Key: Equatable {
        let code: UInt8
        let extended: Bool
    }

    /// The bit, sent with the modifiers, that marks an extended key.
    static let extended: UInt8 = 1 << 4

    /// The modifier each modifier key holds, by HID usage.
    static let modifierOfKey: [Int: KeyModifiers] = [
        0xE0: .control, 0xE1: .shift, 0xE2: .option, 0xE3: .command,
        0xE4: .control, 0xE5: .shift, 0xE6: .option, 0xE7: .command,
    ]

    /// The key a press holds for each modifier, by HID usage, in the order
    /// they go down: the left-hand Control, Option, Shift and Command, in
    /// the order macOS lists them.
    static let keysForModifiers: [(modifier: KeyModifiers, usage: Int)] = [
        (.control, 0xE0), (.option, 0xE2), (.shift, 0xE1), (.command, 0xE3),
    ]

    /// The key with HID usage `usage`, or nil if the host cannot press it.
    static func key(forUsage usage: Int) -> Key? {
        // Keypad Enter has Return's code, marked extended.
        if usage == 0x58 { return Key(code: 0x0D, extended: true) }
        return codes[usage].map { Key(code: $0, extended: extendedCodes.contains($0)) }
    }

    /// The codes sent with the extended bit, as Daylight's Mac client
    /// sends them: Page Up, Page Down, End, Home, the arrows, Insert and
    /// Forward Delete (0x21 to 0x2E), Keypad /, Right Control, Right
    /// Option and both Command keys. Keypad Enter is extended too.
    static let extendedCodes: Set<UInt8> = Set(0x21...0x2E).union([0x6F, 0xA3, 0xA5, 0x5B, 0x5C])

    /// The code of each key the host can press, by HID usage, except
    /// Keypad Enter.
    static let codes: [Int: UInt8] = {
        var codes: [Int: UInt8] = [
            0x27: 0x30, // 0
            0x28: 0x0D, // Return
            0x29: 0x1B, // Escape
            0x2A: 0x08, // Delete (Backspace)
            0x2B: 0x09, // Tab
            0x2C: 0x20, // Space
            0x2D: 0xBD, // - and _
            0x2E: 0xBB, // = and +
            0x2F: 0xDB, // [ and {
            0x30: 0xDD, // ] and }
            0x31: 0xDC, // \ and |
            0x32: 0xDC, // Non-US # and ~, the ISO key in Backslash's place
            0x33: 0xBA, // ; and :
            0x34: 0xDE, // ' and "
            0x35: 0xC0, // ` and ~
            0x36: 0xBC, // , and <
            0x37: 0xBE, // . and >
            0x38: 0xBF, // / and ?
            0x39: 0x14, // Caps Lock
            0x49: 0x2D, // Insert, which the Mac presses as Help
            0x4A: 0x24, // Home
            0x4B: 0x21, // Page Up
            0x4C: 0x2E, // Forward Delete
            0x4D: 0x23, // End
            0x4E: 0x22, // Page Down
            0x4F: 0x27, // Right Arrow
            0x50: 0x25, // Left Arrow
            0x51: 0x28, // Down Arrow
            0x52: 0x26, // Up Arrow
            0x53: 0x90, // Num Lock, which the Mac presses as Clear
            0x54: 0x6F, // Keypad /
            0x55: 0x6A, // Keypad *
            0x56: 0x6D, // Keypad -
            0x57: 0x6B, // Keypad +
            0x62: 0x60, // Keypad 0
            0x63: 0x6E, // Keypad .
            0x64: 0xE2, // The extra key on ISO keyboards, which the Mac presses as Section
            0x67: 0xBB, // Keypad =, which the Mac presses as the = key, as Daylight's Mac client sends it
            0xE0: 0xA2, // Left Control
            0xE1: 0xA0, // Left Shift
            0xE2: 0xA4, // Left Option
            0xE3: 0x5B, // Left Command
            0xE4: 0xA3, // Right Control
            0xE5: 0xA1, // Right Shift
            0xE6: 0xA5, // Right Option
            0xE7: 0x5C, // Right Command
        ]
        // A to Z.
        for offset in 0..<26 { codes[0x04 + offset] = UInt8(0x41 + offset) }
        // 1 to 9.
        for offset in 0..<9 { codes[0x1E + offset] = UInt8(0x31 + offset) }
        // F1 to F12, then F13 to F20.
        for offset in 0..<12 { codes[0x3A + offset] = UInt8(0x70 + offset) }
        for offset in 0..<8 { codes[0x68 + offset] = UInt8(0x7C + offset) }
        // Keypad 1 to 9.
        for offset in 0..<9 { codes[0x59 + offset] = UInt8(0x61 + offset) }
        return codes
    }()
}
