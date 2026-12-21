@testable import DaylightInput
import Foundation
import Testing

/// Messages that press the Mac's mouse buttons and scroll. ``ScrollingTests``
/// covers how a scroll is turned into amounts.
struct ButtonAndScrollTests {
    @Test func matchesTheHostsOwnButton() {
        #expect(InputMessage.button(.left, pressed: true).bytes == Data(HostVectors.button))
    }

    @Test func numbersEachButtonAsTheHostDoes() {
        let numbers: [(MouseButton, UInt8)] = [(.left, 1), (.middle, 2), (.right, 3), (.back, 4), (.forward, 5)]
        for (button, number) in numbers {
            #expect(InputMessage.button(button, pressed: true).bytes == Data([0, 0, 0, 5, 8, 0, 0, 0, number]))
            #expect(InputMessage.button(button, pressed: false).bytes == Data([0, 0, 0, 5, 9, 0, 0, 0, number]))
        }
        #expect(MouseButton.allCases.count == numbers.count)
    }

    @Test func matchesTheHostsOwnScrolls() {
        #expect(InputMessage.scroll(-120, along: .vertical).bytes == Data(HostVectors.verticalScroll))
        #expect(InputMessage.scroll(3, along: .horizontal).bytes == Data(HostVectors.horizontalScroll))
    }

    @Test func makesOnlyButtonsAndScrollsTheHostAccepts() throws {
        for button in MouseButton.allCases {
            for pressed in [true, false] {
                #expect(HostRules.accept(InputMessage.button(button, pressed: pressed).bytes), "\(button) \(pressed)")
            }
        }
        for amount: Int16 in [1, -1, 3, 120, -120, 121, .min, .max] {
            for axis in ScrollAxis.allCases {
                #expect(HostRules.accept(InputMessage.scroll(amount, along: axis).bytes), "\(axis) \(amount)")
            }
        }
    }
}
