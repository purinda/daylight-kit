import Foundation

/// The rules the Daylight host's input decoder applies, as these tests
/// state them: the layout, sizes and field ranges of the host's `input.rs`
/// at 88c4743. A message the kit makes must pass them, or the host drops
/// it. This is the tests' own statement of the rules, not the host's code.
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

    /// One kind of message: how many bytes of fields it has, and which
    /// fields the host allows.
    struct Kind: Sendable {
        let fields: Int
        let allows: @Sendable (Fields) -> Bool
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
        0x5500_0001: Kind(fields: 2) { f in f.int16(0) != 0 },
    ]

    /// Whether the host acts on `message`.
    static func accept(_ message: Data) -> Bool {
        let bytes = [UInt8](message)
        guard (9...18).contains(bytes.count) else { return false }
        let length = bytes[0..<4].reduce(0) { $0 << 8 | Int($1) }
        let discriminator = bytes[4..<8].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard length == bytes.count - 4, let kind = kinds[discriminator], bytes.count - 8 == kind.fields else {
            return false
        }
        return kind.allows(Fields(bytes: Array(bytes[8...])))
    }
}

/// The host's own test messages, from its `tests/input.rs` at 88c4743.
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
}
