import Foundation

/// A mouse button the host can press on the Mac.
public enum MouseButton: Sendable, Hashable, CaseIterable {
    case left
    case middle
    case right
    /// The first extra button, which apps usually take as Back.
    case back
    /// The second extra button, which apps usually take as Forward.
    case forward

    /// The button's number in a message. The host presses its own buttons
    /// 0, 2, 1, 3 and 4 for these.
    var number: UInt8 {
        switch self {
        case .left: 1
        case .middle: 2
        case .right: 3
        case .back: 4
        case .forward: 5
        }
    }
}

extension InputMessage {
    /// Presses `button` on the Mac, or releases it if `pressed` is false.
    ///
    /// The host presses a button only while the pointer is over the picture
    /// of the Mac's display: after a position over it, or a movement. So
    /// send one before the first press. The host ignores a second press of
    /// a button it holds, and a release of a button it does not hold. It
    /// counts presses of one button close together in time and place as a
    /// double or triple click.
    public static func button(_ button: MouseButton, pressed: Bool) -> InputMessage {
        InputMessage(pressed ? .buttonPressed : .buttonReleased) { $0.append(button.number) }
    }
}
