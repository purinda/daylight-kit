import DaylightInput
import Foundation
import Testing

/// Messages that press keys on the Mac.
struct KeyTests {
    /// The message for a key with `code`, pressed, and `modifiers` as sent.
    private func pressed(_ code: UInt8, _ modifiers: UInt8 = 0) -> Data {
        Data([0, 0, 0, 10, 3, 0, 0, 0, 0, code, 0x80, modifiers, 0, 0])
    }

    /// Every code the host's `MacInput.swift` turns into a Mac key.
    private static let hostCodes = Set<UInt8>(
        [0x08, 0x09, 0x0D, 0x10, 0x11, 0x12, 0x14, 0x1B, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28,
         0x2D, 0x2E, 0x5B, 0x5C, 0x6A, 0x6B, 0x6D, 0x6E, 0x6F, 0x90, 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5,
         0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0, 0xDB, 0xDC, 0xDD, 0xDE, 0xE2]
        + Array(0x30...0x39) + Array(0x41...0x5A) + Array(0x60...0x69) + Array(0x70...0x83))

    @Test func matchesTheHostsOwnKey() throws {
        // Keypad Enter with Shift held.
        #expect(try InputMessage.key(0x58, pressed: true, modifiers: .shift).bytes == Data(HostVectors.key))
        var released = HostVectors.key
        released[4] = 4
        #expect(try InputMessage.key(0x58, pressed: false, modifiers: .shift).bytes == Data(released))
    }

    /// The keys Daylight's Mac client marks extended, by HID usage, written
    /// out apart from the kit's rule: Insert, Home, Page Up, Forward Delete,
    /// End, Page Down and the four arrows; Keypad / and Keypad Enter; Right
    /// Control and Right Option; and both Command keys.
    private static let extendedUsages: Set<Int> = [0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F, 0x50, 0x51, 0x52,
                                                   0x54, 0x58, 0xE4, 0xE6, 0xE3, 0xE7]

    @Test func marksTheKeysTheMacClientMarksExtended() throws {
        // Return and Keypad Enter share a code, told apart by the bit.
        #expect(try InputMessage.key(0x28, pressed: true).bytes == pressed(0x0D))
        #expect(try InputMessage.key(0x58, pressed: true).bytes == pressed(0x0D, 0x10))
        // The bit stays set on release, and beside every modifier.
        #expect(try InputMessage.key(0x52, pressed: true, modifiers: .shift).bytes == pressed(0x26, 0x11))
        var released = pressed(0x26, 0x1F)
        released[4] = 4
        #expect(try InputMessage.key(0x52, pressed: false, modifiers: KeyModifiers(rawValue: 0xFF)).bytes == released)
        // The left and right modifier keys differ, as on the Mac client.
        #expect(try InputMessage.key(0xE0, pressed: true).bytes == pressed(0xA2))
        #expect(try InputMessage.key(0xE4, pressed: true).bytes == pressed(0xA3, 0x10))
        #expect(try InputMessage.key(0xE2, pressed: true).bytes == pressed(0xA4))
        #expect(try InputMessage.key(0xE6, pressed: true).bytes == pressed(0xA5, 0x10))
        #expect(try InputMessage.key(0xE1, pressed: true).bytes == pressed(0xA0))
        #expect(try InputMessage.key(0xE5, pressed: true).bytes == pressed(0xA1))
    }

    @Test func sendsTheFourModifiersAndNothingElse() throws {
        #expect(try InputMessage.key(0x04, pressed: true, modifiers: .control).bytes == pressed(0x41, 0x02))
        #expect(try InputMessage.key(0x04, pressed: true, modifiers: .option).bytes == pressed(0x41, 0x04))
        #expect(try InputMessage.key(0x04, pressed: true, modifiers: .command).bytes == pressed(0x41, 0x08))
        let every = KeyModifiers(rawValue: 0xFF)
        #expect(try InputMessage.key(0x04, pressed: true, modifiers: every).bytes == pressed(0x41, 0x0F))
        #expect(try InputMessage.key(0x58, pressed: true, modifiers: every).bytes == pressed(0x0D, 0x1F))
    }

    /// The code the host expects for each key, by HID usage, written out
    /// apart from the kit's table. Keypad Enter is left out: it shares
    /// Return's code, and the test above covers it.
    private static let expected: [(usage: Int, code: UInt8)] = {
        var pairs: [(usage: Int, code: UInt8)] = []
        // The letter keys are usages 4 to 29, and their codes are the
        // capital letters in ASCII.
        for (index, letter) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ".enumerated() {
            pairs.append((4 + index, letter.asciiValue!))
        }
        // The digit keys run 1 to 9, then 0, and their codes are the
        // digits in ASCII. The keypad's do the same from 0x60.
        for (index, digit) in "1234567890".enumerated() {
            pairs.append((30 + index, digit.asciiValue!))
            pairs.append((89 + index, 0x60 + digit.asciiValue! - 0x30))
        }
        // F1 to F12 are usages 58 to 69, F13 to F20 are 104 to 111, and
        // their codes run on from 0x70.
        for number in 1...20 {
            pairs.append((number <= 12 ? 57 + number : 91 + number, UInt8(0x6F + number)))
        }
        return pairs + [
            (0x28, 0x0D), (0x29, 0x1B), (0x2A, 0x08), (0x2B, 0x09), (0x2C, 0x20), // Return to Space
            (0x2D, 0xBD), (0x2E, 0xBB), (0x2F, 0xDB), (0x30, 0xDD), (0x31, 0xDC), (0x32, 0xDC), // - = [ ] \ #
            (0x33, 0xBA), (0x34, 0xDE), (0x35, 0xC0), (0x36, 0xBC), (0x37, 0xBE), (0x38, 0xBF), // ; ' ` , . /
            (0x39, 0x14), (0x49, 0x2D), (0x4A, 0x24), (0x4B, 0x21), (0x4C, 0x2E), (0x4D, 0x23), (0x4E, 0x22),
            (0x4F, 0x27), (0x50, 0x25), (0x51, 0x28), (0x52, 0x26), // Right, Left, Down, Up
            (0x53, 0x90), (0x54, 0x6F), (0x55, 0x6A), (0x56, 0x6D), (0x57, 0x6B), (0x63, 0x6E), (0x64, 0xE2),
            (0x67, 0xBB), // Keypad =, as the = key
            (0xE0, 0xA2), (0xE1, 0xA0), (0xE2, 0xA4), (0xE3, 0x5B), // Left Control, Shift, Option, Command
            (0xE4, 0xA3), (0xE5, 0xA1), (0xE6, 0xA5), (0xE7, 0x5C), // Right Control, Shift, Option, Command
        ]
    }()

    @Test func pressesEachKeyWithTheCodeTheHostExpects() throws {
        #expect(Self.expected.count == 110)
        for (usage, code) in Self.expected {
            let modifiers: UInt8 = Self.extendedUsages.contains(usage) ? 0x10 : 0
            #expect(try InputMessage.key(usage, pressed: true).bytes == pressed(code, modifiers), "usage \(usage)")
        }
    }

    @Test(arguments: [0x00, 0x01, 0x03, 0x46, 0x47, 0x48, 0x65, 0x66, 0x70, 0x73, 0x7F, 0xE8, -1, 0x1_0004])
    func refusesAKeyTheHostCannotPress(_ usage: Int) {
        #expect(outcome { () throws(InputMessageError) in try InputMessage.key(usage, pressed: true) }
                == .failure(.unsupportedKey(usage)))
    }

    @Test func makesOnlyKeysTheHostAcceptsAndCanPress() throws {
        var pressable = 0
        for usage in -1...0x100 {
            for (pressed, modifiers) in [(true, KeyModifiers()), (false, KeyModifiers(rawValue: 0xFF))] {
                guard let message = try? InputMessage.key(usage, pressed: pressed, modifiers: modifiers) else { continue }
                #expect(HostRules.accept(message.bytes), "usage \(usage)")
                #expect(Self.hostCodes.contains(message.bytes[9]), "usage \(usage)")
                if pressed { pressable += 1 }
            }
        }
        // 26 letters, 10 digits, 20 function keys, 18 on the keypad, 8
        // modifiers, 12 symbol keys, and Return, Escape, Delete, Tab, Space,
        // Caps Lock, Insert, Home, Page Up, Forward Delete, End, Page Down,
        // the four arrows and the extra ISO key.
        #expect(pressable == 111)
    }
}
