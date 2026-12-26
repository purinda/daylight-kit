import DaylightWire
import Foundation

/// A screen offered by this Mac. IDs last only for the current hosting run.
public struct DesktopDisplay: Identifiable, Sendable, Equatable {
    public let id: UInt8
    public let title: String

    public init(id: UInt8, title: String) {
        self.id = id
        self.title = title
    }
}

/// The active display stays selected until the first picture of its
/// replacement is decoded. A failed choice can be tried again.
public struct DesktopDisplays: Sendable, Equatable {
    public let options: [DesktopDisplay]
    public let active: UInt8
    public let switching: UInt8?
    public let failed: UInt8?

    /// No display list received. Hosts without this extension never send one.
    public static let empty = DesktopDisplays()

    public init(options: [DesktopDisplay] = [], active: UInt8 = 0, switching: UInt8? = nil, failed: UInt8? = nil) {
        self.options = options
        self.active = active
        self.switching = switching
        self.failed = failed
    }
}

/// Optional media messages on the ordered control stream. A successful
/// result gives the number of the first picture of the new display. Zero
/// is a valid number when the picture counter wraps.
enum DisplayMessage: Equatable {
    case list(DesktopDisplays)
    case result(id: UInt8, serial: UInt32, firstFrame: UInt32?)

    static let request = Data([MediaMessage.version, 10])

    static func select(_ id: UInt8, serial: UInt32) -> Data { choice(12, id, serial) }
    static func confirm(_ id: UInt8, serial: UInt32) -> Data { choice(14, id, serial) }

    private static func choice(_ kind: UInt8, _ id: UInt8, _ serial: UInt32) -> Data {
        var bytes = ByteWriter(capacity: 7)
        bytes.append([MediaMessage.version, kind, id])
        bytes.appendBigEndian(serial)
        return bytes.data
    }

    init?(_ bytes: Data) {
        guard bytes.count <= 1024 else { return nil }
        var reader = ByteReader(bytes)
        do {
            guard try reader.readByte() == MediaMessage.version else { return nil }
            switch try reader.readByte() {
            case 11:
                let active = try reader.readByte(), count = try reader.readByte()
                guard (1...10).contains(count) else { return nil }
                var options: [DesktopDisplay] = []
                for _ in 0..<count {
                    let id = try reader.readByte(), length = try reader.readByte()
                    guard id != 0, !options.contains(where: { $0.id == id }), (1...96).contains(length),
                          let name = String(data: try reader.read(Int(length)), encoding: .utf8),
                          !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
                    options.append(DesktopDisplay(id: id, title: name))
                }
                guard options.contains(where: { $0.id == active }) else { return nil }
                self = .list(DesktopDisplays(options: options, active: active))
            case 13:
                let id = try reader.readByte(), serial = try reader.readBigEndian(UInt32.self)
                let success = try reader.readByte(), frame = try reader.readBigEndian(UInt32.self)
                guard id != 0, serial != 0, success <= 1 else { return nil }
                self = .result(id: id, serial: serial, firstFrame: success == 1 ? frame : nil)
            default: return nil
            }
            try reader.finish()
        } catch { return nil }
    }
}
