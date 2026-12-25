import Foundation

/// A standard system pointer. Its hot spot, not its top left, is at the
/// reported place. The host maps unrecognised shapes to the arrow.
public enum CursorShape: UInt8, Sendable, CaseIterable {
    case arrow = 0, iBeam, pointingHand, crosshair, openHand, closedHand
    case resizeHorizontal, resizeVertical, notAllowed
}

/// A cursor the client draws separately from the desktop picture. Receiving
/// one confirms that the Mac has omitted the cursor from every picture.
public struct DesktopCursor: Sendable, Equatable {
    public let place: PointerPlace
    public let shape: CursorShape
    public let visible: Bool
    /// Number of ordered input messages processed since play, modulo 2^32.
    /// Include every element of each successfully sent array, even keys.
    public let acknowledgedInputs: UInt32
    /// Display extent in Mac points, before fitting it into the picture.
    public let displayWidth: Int
    public let displayHeight: Int

    public init(place: PointerPlace, shape: CursorShape, visible: Bool, acknowledgedInputs: UInt32,
                displayWidth: Int, displayHeight: Int) {
        self.place = place
        self.shape = shape
        self.visible = visible
        self.acknowledgedInputs = acknowledgedInputs
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
    }

    /// Big-endian. See the cursor record in the README. A future cursor
    /// glyph must not make the pointer disappear on an older receiver.
    init?(_ message: Data) {
        guard message.count >= 16 else { return nil }
        let record: DesktopCursor? = message.withUnsafeBytes { bytes in
            guard bytes[0] == MediaMessage.version, bytes[1] == 7 else { return nil }
            let width = bytes.bigEndian(UInt16.self, at: 12)
            let height = bytes.bigEndian(UInt16.self, at: 14)
            guard width > 0, height > 0 else { return nil }
            let place: PointerPlace
            switch bytes[2] {
            case 0: place = .elsewhere
            case 1, 3:
                let x = bytes.bigEndian(UInt16.self, at: 3)
                let y = bytes.bigEndian(UInt16.self, at: 5)
                place = .shown(x: Double(x) / Double(UInt16.max), y: Double(y) / Double(UInt16.max))
            default: return nil
            }
            return DesktopCursor(place: place, shape: CursorShape(rawValue: bytes[7]) ?? .arrow,
                                 visible: bytes[2] == 3, acknowledgedInputs: bytes.bigEndian(UInt32.self, at: 8),
                                 displayWidth: Int(width), displayHeight: Int(height))
        }
        guard let record else { return nil }
        self = record
    }
}
