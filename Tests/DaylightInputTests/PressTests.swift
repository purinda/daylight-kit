import DaylightInput
import Foundation
import Testing

/// How the host presses keys on the Mac for key messages, as its
/// `MacInput.swift` does, in the tests' own words. It holds a key from its
/// press to its release, and ignores a press of a key it holds and a
/// release of one it doesn't. Each key event gets the modifiers its
/// message carries, less a released modifier key's own, with those of the
/// modifier keys the host holds. Keys are told apart by the code each
/// message carries, as each code the kit sends names a different Mac key,
/// and Keypad Enter by its extended bit. Text it types exactly with no
/// modifier key held, and otherwise takes as presses of its characters'
/// keys with those modifiers.
private struct HostKeys {
    /// A key event the Mac gets.
    struct Event: Equatable {
        let key: Int
        let down: Bool
        let modifiers: UInt8
    }

    /// Text the Mac gets, and the modifiers held as it does.
    struct Typed: Equatable {
        let text: String
        let modifiers: UInt8
    }

    /// The modifier each modifier key holds, by its code.
    static let modifierOfCode: [Int: UInt8] = [0xA0: 1, 0xA1: 1, 0xA2: 2, 0xA3: 2, 0xA4: 4, 0xA5: 4, 0x5B: 8, 0x5C: 8]

    private(set) var held: [Int] = []
    private(set) var events: [Event] = []
    private(set) var typed: [Typed] = []
    private(set) var ignored = 0

    var heldModifiers: UInt8 {
        held.reduce(0) { $0 | (Self.modifierOfCode[$1] ?? 0) }
    }

    mutating func take(_ message: InputMessage) {
        #expect(HostRules.accept(message.bytes))
        let bytes = [UInt8](message.bytes)
        if bytes[4] == 0x17 {
            return typed.append(Typed(text: String(decoding: bytes[8...], as: UTF8.self), modifiers: heldModifiers))
        }
        let down = bytes[4] == 3
        let key = bytes[9] == 0x0D && bytes[11] & 0x10 != 0 ? 0x10D : Int(bytes[9])
        if down {
            guard !held.contains(key) else { return ignored += 1 }
            held.append(key)
        } else {
            guard let index = held.firstIndex(of: key) else { return ignored += 1 }
            held.remove(at: index)
        }
        var modifiers = bytes[11] & 0x0F
        if !down, let own = Self.modifierOfCode[key] { modifiers &= ~own }
        events.append(Event(key: key, down: down, modifiers: modifiers | heldModifiers))
    }
}

/// Pressing a key once with its modifiers.
struct PressTests {
    /// A key message: down or up, the key's code, and the modifiers byte.
    private func key(_ down: Bool, _ code: UInt8, _ modifiers: UInt8) -> Data {
        Data([0, 0, 0, 10, down ? 3 : 4, 0, 0, 0, 0, code, 0x80, modifiers, 0, 0])
    }

    private func press(_ usage: Int, _ modifiers: KeyModifiers = []) throws -> [Data] {
        try InputMessage.press(usage, modifiers: modifiers).map(\.bytes)
    }

    @Test func pressesAKeyAloneDownThenUp() throws {
        #expect(try press(0x04) == [key(true, 0x41, 0), key(false, 0x41, 0)])
    }

    @Test func holdsTheModifierKeyAroundTheKey() throws {
        // Command-Z. Left Command is an extended key.
        #expect(try press(0x1D, .command)
                == [key(true, 0x5B, 0x18), key(true, 0x5A, 0x08), key(false, 0x5A, 0x08), key(false, 0x5B, 0x10)])
        // Shift-Up Arrow, an extended key.
        #expect(try press(0x52, .shift)
                == [key(true, 0xA0, 0x01), key(true, 0x26, 0x11), key(false, 0x26, 0x11), key(false, 0xA0, 0x00)])
    }

    @Test func pressesTheModifierKeysInOrderAndReleasesThemInReverse() throws {
        // Control-Option-Shift-Command-Tab.
        #expect(try press(0x2B, [.control, .option, .shift, .command]) == [
            key(true, 0xA2, 0x02), key(true, 0xA4, 0x06), key(true, 0xA0, 0x07), key(true, 0x5B, 0x1F),
            key(true, 0x09, 0x0F), key(false, 0x09, 0x0F),
            key(false, 0x5B, 0x17), key(false, 0xA0, 0x06), key(false, 0xA4, 0x02), key(false, 0xA2, 0x00),
        ])
        // Bits other than the four modifiers are never sent.
        #expect(try press(0x2B, KeyModifiers(rawValue: 0xFF)) == press(0x2B, [.control, .option, .shift, .command]))
        #expect(try press(0x04, KeyModifiers(rawValue: 0xF0)) == press(0x04))
    }

    @Test func pressesAModifierKeyOnce() throws {
        // Right Shift with Shift: Left Shift holds Shift through it.
        #expect(try press(0xE5, .shift)
                == [key(true, 0xA0, 0x01), key(true, 0xA1, 0x01), key(false, 0xA1, 0x01), key(false, 0xA0, 0x00)])
        // Left Shift with Shift and Command: Left Shift goes down once.
        #expect(try press(0xE1, [.shift, .command])
                == [key(true, 0x5B, 0x18), key(true, 0xA0, 0x09), key(false, 0xA0, 0x08), key(false, 0x5B, 0x10)])
        // Right Control alone, an extended key.
        #expect(try press(0xE4) == [key(true, 0xA3, 0x12), key(false, 0xA3, 0x10)])
    }

    @Test func refusesAKeyTheHostCannotPress() {
        #expect(outcome { () throws(InputMessageError) in try InputMessage.press(0x66, modifiers: .command) }
                == .failure(.unsupportedKey(0x66)))
    }

    @Test func pressesEveryKeyWithEveryModifierAsTheMacExpects() throws {
        var pressed = 0
        for usage in -1...0x100 {
            for bits in UInt8(0)...15 {
                let modifiers = KeyModifiers(rawValue: bits)
                guard let messages = try? InputMessage.press(usage, modifiers: modifiers) else { continue }
                var host = HostKeys()
                var carried: [UInt8] = []
                for message in messages {
                    host.take(message)
                    // Each message carries the modifiers held once it
                    // takes effect.
                    carried.append(message.bytes[11] & 0x0F)
                    #expect(carried.last == host.heldModifiers, "usage \(usage) with \(bits)")
                }
                // The host acted on every message, the Mac saw the key go
                // down with the modifiers asked for, and nothing stays held.
                let own = HostKeys.modifierOfCode[Int(messages[messages.count / 2 - 1].bytes[9])] ?? 0
                let keyDown = host.events[messages.count / 2 - 1]
                #expect(host.ignored == 0 && host.held.isEmpty && keyDown.down, "usage \(usage) with \(bits)")
                #expect(keyDown.modifiers == bits | own, "usage \(usage) with \(bits)")
                if bits == 0 { pressed += 1 }
            }
        }
        #expect(pressed == 111)
    }

    @Test func pressesACharactersKeyWithItsModifiersHeld() throws {
        func press(_ character: Character, _ modifiers: KeyModifiers) throws -> [Data] {
            try InputMessage.press(keyFor: character, modifiers: modifiers).map(\.bytes)
        }
        // Command-C.
        #expect(try press("c", .command) == [
            key(true, 0x5B, 0x18), Data([0, 0, 0, 5, 0x17, 0, 0, 0, 0x63]), key(false, 0x5B, 0x10),
        ])
        // Control-Shift-é, a key only some layouts have.
        #expect(try press("\u{e9}", [.shift, .control]) == [
            key(true, 0xA2, 0x02), key(true, 0xA0, 0x03), Data([0, 0, 0, 6, 0x17, 0, 0, 0, 0xc3, 0xa9]),
            key(false, 0xA0, 0x02), key(false, 0xA2, 0x00),
        ])
        // A capital is sent as it is, and holds no Shift of its own.
        #expect(try press("C", .command) == [
            key(true, 0x5B, 0x18), Data([0, 0, 0, 5, 0x17, 0, 0, 0, 0x43]), key(false, 0x5B, 0x10),
        ])
    }

    @Test func holdsExactlyTheModifiersAskedForAroundACharacter() throws {
        for bits in UInt8(0)...255 {
            let modifiers = KeyModifiers(rawValue: bits)
            for character: Character in ["c", "?", "\u{e9}", "\u{1f468}\u{200d}\u{1f469}"] {
                let messages = try InputMessage.press(keyFor: character, modifiers: modifiers)
                var host = HostKeys()
                for message in messages {
                    host.take(message)
                    if message.bytes[4] != 0x17 { #expect(message.bytes[11] & 0x0F == host.heldModifiers) }
                }
                #expect(host.typed == [HostKeys.Typed(text: String(character), modifiers: bits & 0x0F)])
                #expect(host.ignored == 0 && host.held.isEmpty)
                // Without modifiers the character is only typed.
                if bits & 0x0F == 0 { #expect(try messages == InputMessage.text(String(character))) }
            }
        }
    }

    @Test func refusesACharacterThatIsAKeyOfItsOwn() {
        for character: Character in ["\r", "\n", "\r\n", "\t", "\u{1b}", "\u{7f}", "\u{8}", "\u{f700}"] {
            for modifiers: KeyModifiers in [[], .command] {
                #expect(outcome { () throws(InputMessageError) in
                    try InputMessage.press(keyFor: character, modifiers: modifiers)
                } == .failure(.unsupportedText), "\(character.debugDescription)")
            }
        }
    }
}
