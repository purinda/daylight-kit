import DaylightInput
import Foundation
import Testing

/// Typing text.
struct TextTests {
    /// The text each message for `text` carries, once the host's rules have
    /// accepted it.
    private func carried(_ text: String) throws -> [String] {
        try InputMessage.text(text).map { message in
            #expect(HostRules.accept(message.bytes))
            #expect(Array(message.bytes[4..<8]) == [0x17, 0, 0, 0])
            return try #require(String(bytes: message.bytes[8...], encoding: .utf8))
        }
    }

    private func refuses(_ text: String) -> Bool {
        outcome { () throws(InputMessageError) in try InputMessage.text(text) } == .failure(.unsupportedText)
    }

    @Test func typesTheHostsOwnTextAsItsMessages() throws {
        for text in HostVectors.typed {
            #expect(try InputMessage.text(text).map(\.bytes) == [Data(HostVectors.text(Array(text.utf8)))], "\(text)")
        }
        // Written out: a length of 6, the kind, then é as UTF-8.
        #expect(try InputMessage.text("\u{e9}").map(\.bytes) == [Data([0, 0, 0, 6, 0x17, 0, 0, 0, 0xc3, 0xa9])])
        #expect(try InputMessage.text("").isEmpty)
    }

    @Test func refusesTheTextTheHostRefuses() {
        for text in HostVectors.refusedText { #expect(refuses(text), "\(text.debugDescription)") }
        // A line break of two scalars is one character. Text is refused
        // whole, whichever message the character would be in.
        #expect(refuses("\r\n"))
        #expect(refuses(String(repeating: "a", count: 300) + "\t"))
        #expect(refuses("e\u{301}\u{9f}"))
    }

    @Test func agreesWithTheHostAboutEveryCodePoint() throws {
        // Every code point its rules tell apart is below U+10000. The rest
        // are checked at the ends of each plane.
        let higher = (UInt32(1)...16).flatMap { [$0 << 16, $0 << 16 | 0xFFFF] }
        var refused = 0
        for value in Array(0...0xFFFF) + higher {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let message = try? InputMessage.text(String(scalar)).first
            let accepted = HostRules.accept(Data(HostVectors.text(Array(String(scalar).utf8))))
            if (message != nil) != accepted { Issue.record("U+\(String(value, radix: 16))") }
            if message == nil { refused += 1 }
        }
        // 65 control characters and 256 key codes.
        #expect(refused == 65 + 256)
    }

    @Test func splitsLongTextBetweenCharacters() throws {
        let family = "\u{1f468}\u{200d}\u{1f469}" // One character of 11 bytes.
        func letters(_ count: Int) -> String { String(repeating: "a", count: count) }
        #expect(try carried(letters(249)) == [letters(248), "a"])
        #expect(try carried(letters(497)) == [letters(248), letters(248), "a"])
        // One that just fits, and one that would be cut.
        #expect(try carried(letters(237) + family + "b") == [letters(237) + family, "b"])
        #expect(try carried(letters(238) + family + "b") == [letters(238), family + "b"])
        // Accents stay with their letter, exactly as given.
        let accented = String(repeating: "e\u{301}", count: 100)
        let pieces = try carried(accented)
        #expect(pieces.map(\.utf8.count) == [246, 54])
        #expect(Array(pieces.joined().utf8) == Array(accented.utf8))
    }

    @Test func refusesACharacterTooLongForOneMessage() throws {
        // é in one scalar, then accents of 2 bytes each.
        let longest = "\u{e9}" + String(repeating: "\u{301}", count: 123)
        #expect(longest.count == 1 && longest.utf8.count == 248)
        #expect(try carried("a" + longest + "a") == ["a", longest, "a"])
        #expect(refuses("a" + longest + "\u{301}"))
        #expect(refuses("e\u{301}" + String(repeating: "\u{301}", count: 123)))
    }
}
