import Foundation
import Testing
@testable import DaylightMedia

@Suite struct DisplayMessageTests {
    @Test func usesBigEndianSerialsAndFrameNumbers() {
        #expect(DisplayMessage.request == Data([1, 10]))
        #expect(DisplayMessage.select(2, serial: 0x12345678) == Data([1, 12, 2, 18, 52, 86, 120]))
        #expect(DisplayMessage.confirm(2, serial: 0x12345678) == Data([1, 14, 2, 18, 52, 86, 120]))
        let result = Data([1, 13, 2, 18, 52, 86, 120, 1, 1, 2, 3, 4])
        #expect(DisplayMessage(result) == .result(id: 2, serial: 0x12345678, firstFrame: 0x01020304))
        #expect(DisplayMessage(Data([1, 13, 2, 0, 0, 0, 1, 1, 0, 0, 0, 0])) == .result(id: 2, serial: 1, firstFrame: 0))
        #expect(DisplayMessage(Data([1, 13, 2, 0, 0, 0, 1, 0, 0, 0, 0, 0])) == .result(id: 2, serial: 1, firstFrame: nil))
        for length in 0..<result.count { #expect(DisplayMessage(result.prefix(length)) == nil) }
        #expect(DisplayMessage(result + [0]) == nil)
        for (index, byte) in [(0, 2), (1, 14), (2, 0), (7, 2)] {
            var bad = result
            bad[index] = UInt8(byte)
            #expect(DisplayMessage(bad) == nil)
        }
    }

    @Test func readsUniqueScreensAndUTF8TitlesInHostOrder() {
        let list = Data([1, 11, 8, 2, 8, 3, 0xE5, 0xB1, 0x8F, 3, 1, 66])
        let options = [DesktopDisplay(id: 8, title: "屏"), DesktopDisplay(id: 3, title: "B")]
        #expect(DisplayMessage((Data([7, 8]) + list).dropFirst(2)) == .list(DesktopDisplays(options: options, active: 8)))
        for length in 0..<list.count { #expect(DisplayMessage(list.prefix(length)) == nil) }
        #expect(DisplayMessage(list + [0]) == nil)
        for (index, byte) in [(2, 1), (3, 0), (3, 11), (4, 0), (5, 0), (6, 255), (9, 8), (11, 10), (11, 32)] {
            var bad = list
            bad[index] = UInt8(byte)
            #expect(DisplayMessage(bad) == nil)
        }
    }

    @Test func limitsBothTheListAndEachTitleByByteCount() {
        func list(_ count: UInt8, _ length: UInt8) -> Data {
            var data = Data([1, 11, 1, count])
            for id in 1...count { data += Data([id, length]) + Data(repeating: 65, count: Int(length)) }
            return data
        }
        #expect(DisplayMessage(list(10, 96)) != nil)
        #expect(DisplayMessage(list(11, 1)) == nil)
        #expect(DisplayMessage(list(1, 97)) == nil)
        #expect(DisplayMessage(list(1, 0)) == nil)
    }
}
