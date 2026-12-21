import Foundation
import Testing

/// The tests' statement of the host's rules, checked against the host's own
/// test messages before any test relies on it.
struct HostRulesTests {
    /// `vector` with the byte at `index` set to `value`.
    private func changing(_ vector: [UInt8], _ index: Int, to value: UInt8) -> Data {
        var bytes = vector
        bytes[index] = value
        return Data(bytes)
    }

    @Test func acceptsTheHostsOwnMessages() {
        for vector in HostVectors.all { #expect(HostRules.accept(Data(vector)), "\(vector)") }
        // A key released, with a VK the client did not mark.
        var released = HostVectors.key
        released[4] = 4
        released.replaceSubrange(8..<12, with: [1, 0xa3, 0, 0x1f])
        #expect(HostRules.accept(Data(released)))
        // The pointer at the first position.
        var origin = HostVectors.position
        origin.replaceSubrange(8..<12, with: [0, 0, 0, 0])
        #expect(HostRules.accept(Data(origin)))
        for discriminator: UInt8 in [8, 9] {
            for button: UInt8 in 1...5 {
                #expect(HostRules.accept(Data([0, 0, 0, 5, discriminator, 0, 0, 0, button])))
            }
        }
    }

    @Test func refusesEveryOtherSizeEvenWithAMatchingLength() {
        for vector in HostVectors.all {
            for size in 0...19 where size != vector.count {
                var bytes = Array(vector.prefix(size))
                bytes += Array(repeating: 0, count: size - bytes.count)
                #expect(!HostRules.accept(Data(bytes)))
                if size >= 4 {
                    bytes[3] = UInt8(size - 4)
                    #expect(!HostRules.accept(Data(bytes)))
                }
            }
        }
    }

    @Test func refusesAChangedLengthOrDiscriminator() {
        for vector in HostVectors.all {
            for index in 0..<8 { #expect(!HostRules.accept(changing(vector, index, to: vector[index] ^ 0xff))) }
        }
        // Startup haptics and an unknown kind.
        for discriminator: UInt8 in [0x0d, 0xff] {
            #expect(!HostRules.accept(Data([0, 0, 0, 6, discriminator, 0, 0, 0, 1, 0])))
        }
    }

    @Test func acceptsOnlyTextThatTypesSomething() {
        for text in HostVectors.typed { #expect(HostRules.accept(Data(HostVectors.text(Array(text.utf8)))), "\(text)") }
        for text in HostVectors.refusedText {
            #expect(!HostRules.accept(Data(HostVectors.text(Array(text.utf8)))), "\(text.debugDescription)")
        }
        for bytes in HostVectors.brokenText + [[], Array(repeating: 0x61, count: 249)] {
            #expect(!HostRules.accept(Data(HostVectors.text(bytes))), "\(bytes)")
        }
        // A length one less than the text's.
        var short = HostVectors.text([0x61, 0x62])
        short[3] -= 1
        #expect(!HostRules.accept(Data(short)))
    }

    @Test func refusesFieldsOutsideTheirRanges() {
        let refused: [(vector: [UInt8], index: Int, value: UInt8)] = [
            (HostVectors.key, 8, 2), (HostVectors.key, 9, 0), (HostVectors.key, 9, 255),
            (HostVectors.key, 10, 1), (HostVectors.key, 11, 32), (HostVectors.key, 12, 1), (HostVectors.key, 13, 1),
            (HostVectors.position, 8, 15), (HostVectors.position, 10, 0xff), (HostVectors.position, 11, 0x70),
            (HostVectors.position, 13, 1), (HostVectors.position, 14, 0xff), (HostVectors.position, 16, 0x80),
            (HostVectors.button, 8, 0), (HostVectors.button, 8, 6),
            (HostVectors.verticalScroll, 10, 0), (HostVectors.verticalScroll, 13, 1),
        ]
        for (vector, index, value) in refused {
            #expect(!HostRules.accept(changing(vector, index, to: value)), "byte \(index) = \(value) of \(vector)")
        }
        var noArea = HostVectors.position
        noArea.replaceSubrange(8..<16, with: repeatElement(0, count: 8))
        #expect(!HostRules.accept(Data(noArea)))
        for vector in [HostVectors.movement, HostVectors.verticalScroll, HostVectors.horizontalScroll] {
            let still = Array(vector[..<8]) + Array(repeating: 0, count: vector.count - 8)
            #expect(!HostRules.accept(Data(still)))
        }
    }
}
