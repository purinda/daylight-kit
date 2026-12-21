import DaylightInput
import Foundation
import Testing

/// Messages that press the Mac's mouse buttons and scroll.
struct ButtonAndScrollTests {
    /// Runs `body`, keeping its typed error.
    private func outcome(_ body: () throws(InputMessageError) -> InputMessage) -> Result<Data, InputMessageError> {
        do throws(InputMessageError) { return .success(try body().bytes) } catch { return .failure(error) }
    }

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

    @Test func matchesTheHostsOwnScrolls() throws {
        #expect(try InputMessage.scroll(vertically: -InputMessage.scrollPerNotch).bytes == Data(HostVectors.verticalScroll))
        #expect(try InputMessage.scroll(horizontally: InputMessage.scrollPerPoint).bytes
                == Data(HostVectors.horizontalScroll))
    }

    @Test func refusesAScrollOfZero() {
        #expect(outcome { () throws(InputMessageError) in try InputMessage.scroll(vertically: 0) } == .failure(.zero))
        #expect(outcome { () throws(InputMessageError) in try InputMessage.scroll(horizontally: 0) } == .failure(.zero))
    }

    @Test func makesOnlyButtonsAndScrollsTheHostAccepts() throws {
        for button in MouseButton.allCases {
            for pressed in [true, false] {
                #expect(HostRules.accept(InputMessage.button(button, pressed: pressed).bytes), "\(button) \(pressed)")
            }
        }
        for amount: Int16 in [1, -1, 3, 120, -120, 121, .min, .max] {
            #expect(HostRules.accept(try InputMessage.scroll(vertically: amount).bytes), "vertical \(amount)")
            #expect(HostRules.accept(try InputMessage.scroll(horizontally: amount).bytes), "horizontal \(amount)")
        }
    }
}
