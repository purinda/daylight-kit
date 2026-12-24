import Foundation
import Testing
@testable import DaylightMedia

/// The messages that say where the Mac's pointer is. The Mac's own tests
/// can read the same file, so that a change on either side which the other
/// can't read fails there.
@Suite struct PointerPlaceTests {
    private struct Vectors: Decodable {
        struct Message: Decodable { let name, bytes: String }
        struct Place: Decodable {
            let name, bytes: String
            let display, picture, pointer: [Double]
        }

        let requests, elsewhere, ignored: [Message]
        let places: [Place]
    }

    private let vectors: Vectors

    init() throws {
        let url = try #require(Bundle.module.url(forResource: "pointer-v1", withExtension: "json",
                                                 subdirectory: "Fixtures"))
        vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    private func data(_ hexadecimal: String) throws -> Data {
        let digits = Array(hexadecimal)
        try #require(digits.count.isMultiple(of: 2))
        return try Data(stride(from: 0, to: digits.count, by: 2).map {
            try #require(UInt8(String(digits[$0...$0 + 1]), radix: 16))
        })
    }

    @Test func asksTheMacToBeginAndToStop() throws {
        #expect(vectors.requests.map(\.name) == ["Begin", "Stop"])
        #expect(try vectors.requests.map { try data($0.bytes) }
            == [true, false].map { MediaMessage.pointerPlaces(wanted: $0).bytes })
    }

    /// Where each pointer is in the picture is worked out here from its
    /// display, which has black beside it where the shapes differ.
    @Test func readsWhereThePointerIsInThePicture() throws {
        #expect(vectors.places.count == 10)
        for vector in vectors.places {
            guard case .shown(let x, let y) = PointerPlace(try data(vector.bytes)) else {
                Issue.record("\(vector.name) was not read")
                continue
            }
            let scale = min(vector.picture[0] / vector.display[0], vector.picture[1] / vector.display[1])
            for (side, read) in [x, y].enumerated() {
                let black = (vector.picture[side] - vector.display[side] * scale) / 2
                let expected = (black + vector.pointer[side] * scale) / vector.picture[side]
                #expect(abs(read - expected) <= 0.5001 / 65_535, "\(vector.name)")
            }
        }
    }

    @Test func readsThatThePointerIsOnAnotherDisplay() throws {
        for vector in vectors.elsewhere { #expect(PointerPlace(try data(vector.bytes)) == .elsewhere) }
        // Whatever the rest says.
        #expect(PointerPlace(Data([1, 5, 0, 0xFF, 0xFF, 1, 2])) == .elsewhere)
    }

    /// The edges are exact, and nothing a message can say is past them.
    @Test func theEdgesOfThePictureAreItsEnds() {
        #expect(PointerPlace(Data([1, 5, 1, 0, 0, 0xFF, 0xFF])) == .shown(x: 0, y: 1))
        #expect(PointerPlace(Data([1, 5, 1, 0xFF, 0xFF, 0, 0])) == .shown(x: 1, y: 0))
        #expect(PointerPlace(Data([1, 5, 1, 0, 1, 0xFF, 0xFE])) == .shown(x: 1 / 65_535, y: 65_534 / 65_535))
    }

    @Test func passesOverWhatNoMacSends() throws {
        for vector in vectors.ignored { #expect(PointerPlace(try data(vector.bytes)) == nil, "\(vector.name)") }
        let whole: [UInt8] = [1, 5, 1, 0x40, 0, 0xC0, 0]
        for length in 0..<whole.count { #expect(PointerPlace(Data(whole.prefix(length))) == nil) }
        for index in 0...2 {
            for value in UInt8.min...UInt8.max {
                var bytes = whole
                bytes[index] = value
                let isRead = PointerPlace(Data(bytes)) != nil
                #expect(isRead == (value == whole[index] || (index == 2 && value == 0)), "byte \(index) as \(value)")
            }
        }
        // Nor does it take what this device itself says for a place.
        #expect(PointerPlace(MediaMessage.pointerPlaces(wanted: true).bytes) == nil)
    }

    /// A later version may add to the end. A slice is read from its start.
    @Test func readsWhatALaterVersionAddsTo() {
        let whole = PointerPlace(Data([1, 5, 1, 0x40, 0, 0xC0, 0]))
        #expect(whole != nil)
        #expect(PointerPlace(Data([1, 5, 1, 0x40, 0, 0xC0, 0, 9, 9])) == whole)
        #expect(PointerPlace(Data([7, 7, 1, 5, 1, 0x40, 0, 0xC0, 0]).dropFirst(2)) == whole)
    }
}
