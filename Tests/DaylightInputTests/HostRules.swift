import Foundation

/// The rules the Daylight host's input decoder applies, as these tests
/// state them: the layout, sizes and field ranges of the host's `input.rs`
/// at 88c4743, and its rules for text at 816c965. A message the kit makes
/// must pass them, or the host drops it. This is the tests' own statement
/// of the rules, not the host's code.
enum HostRules {
    /// The fields after the length and the discriminator.
    struct Fields {
        let bytes: [UInt8]

        subscript(_ index: Int) -> UInt8 { bytes[index] }

        /// The signed 16-bit field at `offset`, big-endian.
        func int16(_ offset: Int) -> Int {
            Int(Int16(bitPattern: UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])))
        }
    }

    /// One kind of message: how many bytes of fields it can have, and
    /// which fields the host allows.
    struct Kind: Sendable {
        let sizes: ClosedRange<Int>
        let allows: @Sendable (Fields) -> Bool

        init(sizes: ClosedRange<Int>, allows: @escaping @Sendable (Fields) -> Bool) {
            self.sizes = sizes
            self.allows = allows
        }

        init(fields: Int, allows: @escaping @Sendable (Fields) -> Bool) {
            self.init(sizes: fields...fields, allows: allows)
        }
    }

    private static let key = Kind(fields: 6) { f in
        f[0] <= 1 && (1...254).contains(f[1]) && (f[2] == 0 || f[2] == 0x80) && f[3] <= 31 && f[4] == 0 && f[5] == 0
    }
    private static let button = Kind(fields: 1) { f in (1...5).contains(f[0]) }

    /// Each kind by its discriminator.
    static let kinds: [UInt32: Kind] = [
        0x03: key, 0x04: key,
        0x05: Kind(fields: 10) { f in
            let lastX = f.int16(6), lastY = f.int16(8)
            return f.int16(4) == 0 && lastX > 0 && lastY > 0
                && (0...lastX).contains(f.int16(0)) && (0...lastY).contains(f.int16(2))
        },
        0x07: Kind(fields: 4) { f in f.int16(0) != 0 || f.int16(2) != 0 },
        0x08: button, 0x09: button,
        0x0A: Kind(fields: 6) { f in f.int16(0) != 0 && f.int16(2) == f.int16(0) && f.int16(4) == 0 },
        // Text: UTF-8 with no control character and no AppKit key code.
        0x17: Kind(sizes: 1...248) { f in
            guard let text = String(bytes: f.bytes, encoding: .utf8) else { return false }
            return text.unicodeScalars.allSatisfy { scalar in
                let value = scalar.value
                return value >= 0x20 && !(0x7F...0x9F).contains(value) && !(0xF700...0xF7FF).contains(value)
            }
        },
        0x5500_0001: Kind(fields: 2) { f in f.int16(0) != 0 },
    ]

    /// Whether the host acts on `message`.
    static func accept(_ message: Data) -> Bool {
        let bytes = [UInt8](message)
        guard (9...256).contains(bytes.count) else { return false }
        let length = bytes[0..<4].reduce(0) { $0 << 8 | Int($1) }
        let discriminator = bytes[4..<8].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard length == bytes.count - 4, let kind = kinds[discriminator],
              kind.sizes.contains(bytes.count - 8) else { return false }
        return kind.allows(Fields(bytes: Array(bytes[8...])))
    }
}

/// The host's own test messages, from its `tests/input.rs` at 88c4743, and
/// at 816c965 for text.
enum HostVectors {
    /// Keypad Enter pressed, with Shift held.
    static let key: [UInt8] = [0, 0, 0, 10, 3, 0, 0, 0, 0, 0x0d, 0x80, 0x11, 0, 0]
    /// The pointer at the last position of a 3840 by 2160 area.
    static let position: [UInt8] = [0, 0, 0, 14, 5, 0, 0, 0, 0x0e, 0xff, 8, 0x6f, 0, 0, 0x0e, 0xff, 8, 0x6f]
    /// The pointer moved by the most each way: left 32768 and down 32767.
    static let movement: [UInt8] = [0, 0, 0, 8, 7, 0, 0, 0, 0x80, 0, 0x7f, 0xff]
    /// The left button pressed.
    static let button: [UInt8] = [0, 0, 0, 5, 8, 0, 0, 0, 1]
    /// One wheel notch down.
    static let verticalScroll: [UInt8] = [0, 0, 0, 10, 10, 0, 0, 0, 0xff, 0x88, 0xff, 0x88, 0, 0]
    /// A precise scroll of 3 to the right.
    static let horizontalScroll: [UInt8] = [0, 0, 0, 6, 1, 0, 0, 0x55, 0, 3]

    static let all = [key, position, movement, button, verticalScroll, horizontalScroll]

    /// The message carrying `characters` as text, whether or not the host
    /// accepts it.
    static func text(_ characters: [UInt8]) -> [UInt8] {
        let length = UInt32(4 + characters.count)
        return [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: length >> $0) } + [0x17, 0, 0, 0] + characters
    }

    /// Text the host types: among it a family joined into one character,
    /// the Apple logo in its private code point, and the longest text.
    static let typed = ["a", "?", " ", "\u{e9}", "\u{1f468}\u{200d}\u{1f469}", "\u{f8ff}",
                        String(repeating: "a", count: 248)]

    /// Text the host refuses: Return, a line break, Tab, Delete, Escape and
    /// other control characters, and the codes AppKit uses for keys.
    static let refusedText = ["\r", "a\n", "\t", "\u{7f}", "\u{1b}", "\0", "\u{9b}", "\u{f700}", "a\u{f7ff}"]

    /// Bytes the host refuses as text because they are not UTF-8.
    static let brokenText: [[UInt8]] = [[0xff], [0xc3], [0x61, 0xe2, 0x82], [0xed, 0xa0, 0x80], [0xc0, 0x80]]
}
