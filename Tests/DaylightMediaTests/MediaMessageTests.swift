import Foundation
import Testing
@testable import DaylightMedia

@Suite struct MediaMessageTests {
    /// The bytes a Mac reads, written out by hand from the layout.
    @Test func asksForAKeyframe() {
        #expect(MediaMessage.keyframeRequest(newest: nil).bytes == Data([1, 1, 0, 0, 0, 0, 0]))
        #expect(MediaMessage.keyframeRequest(newest: 0).bytes == Data([1, 1, 1, 0, 0, 0, 0]))
        #expect(MediaMessage.keyframeRequest(newest: 0x1234_5678).bytes == Data([1, 1, 1, 0x12, 0x34, 0x56, 0x78]))
        #expect(MediaMessage.keyframeRequest(newest: .max).bytes == Data([1, 1, 1, 0xFF, 0xFF, 0xFF, 0xFF]))
    }
}
