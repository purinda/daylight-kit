import DaylightDirect
import DaylightWire
import Foundation

/// A sharing stream carries length-prefixed bodies. The first in each
/// direction is a grant, followed by v1 clipboard and file messages.
enum ShareWire {
    static let fileLimit: UInt64 = 8 * 1024 * 1024 * 1024
    static let chunkLimit = 64 * 1024
    static let window = 8 * chunkLimit
    static let receipt = window / 2
    static let bodyLimit = 14 + 8 + chunkLimit

    static func length(of header: Data) throws(WireError) -> Int {
        var reader = ByteReader(header)
        let count = Int(try reader.readBigEndian(UInt32.self))
        try reader.finish()
        guard count == 2 || (14...bodyLimit).contains(count) else { throw .malformed }
        return count
    }

    static func grant(_ body: Data) throws(WireError) -> SharingDirections {
        guard body.count == 2, body.first == 1, let bits = body.last,
              bits & ~SharingDirections.all.rawValue == 0 else { throw .malformed }
        return SharingDirections(rawValue: bits)
    }

    static func valid(text: String) -> Bool {
        (1...32_768).contains(text.utf8.count) && !text.utf8.contains(0)
    }

    static func valid(name: String) -> Bool {
        guard (1...255).contains(name.utf8.count), name != ".", name != "..",
              name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !name.unicodeScalars.contains {
            switch $0.value {
            case 0...31, 47, 58, 92, 127...159, 0x61C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x2069:
                true
            default:
                false
            }
        }
    }
}

struct ShareFrame: Equatable, Sendable {
    enum Body: Equatable, Sendable {
        case text(String)
        case offer(UInt64, String)
        case accept, decline
        case chunk(UInt64, Data)
        case finish(Data)
        case committed, cancelSender, cancelReceiver
        case progress(UInt64)
    }

    let id: UInt64
    let body: Body

    init(_ id: UInt64, _ body: Body) {
        self.id = id
        self.body = body
    }

    /// Locally generated frames have already passed the relevant limits
    /// before consuming an ID or reading the file.
    var wire: Data {
        var tail = ByteWriter()
        let kind: UInt8
        switch body {
        case .text(let text):
            kind = 1
            tail.append(text.utf8)
        case .offer(let size, let name):
            kind = 2
            tail.appendBigEndian(size)
            tail.append(name.utf8)
        case .accept: kind = 3
        case .decline: kind = 4
        case .chunk(let offset, let data):
            kind = 5
            tail.appendBigEndian(offset)
            tail.append(data)
        case .finish(let digest):
            kind = 6
            tail.append(digest)
        case .committed: kind = 7
        case .cancelSender: kind = 8
        case .cancelReceiver: kind = 9
        case .progress(let offset):
            kind = 10
            tail.appendBigEndian(offset)
        }
        var writer = ByteWriter(capacity: 14 + tail.data.count)
        writer.append(1)
        writer.append(kind)
        writer.appendBigEndian(UInt32(tail.data.count))
        writer.appendBigEndian(id)
        writer.append(tail.data)
        return writer.data
    }

    init(wire: Data) throws(WireError) {
        var reader = ByteReader(wire)
        guard try reader.readByte() == 1 else { throw .malformed }
        let kind = try reader.readByte()
        let count = Int(try reader.readBigEndian(UInt32.self))
        id = try reader.readBigEndian(UInt64.self)
        guard id != 0, count == reader.remaining else { throw .malformed }
        switch kind {
        case 1:
            guard let text = String(data: try reader.read(count), encoding: .utf8),
                  ShareWire.valid(text: text) else { throw .malformed }
            body = .text(text)
        case 2:
            let size = try reader.readBigEndian(UInt64.self)
            guard size <= ShareWire.fileLimit,
                  let name = String(data: try reader.read(reader.remaining), encoding: .utf8),
                  ShareWire.valid(name: name) else { throw .malformed }
            body = .offer(size, name)
        case 3: body = .accept
        case 4: body = .decline
        case 5:
            let offset = try reader.readBigEndian(UInt64.self)
            guard (1...ShareWire.chunkLimit).contains(reader.remaining),
                  offset <= ShareWire.fileLimit - UInt64(reader.remaining) else { throw .malformed }
            body = .chunk(offset, try reader.read(reader.remaining))
        case 6: body = .finish(try reader.read(32))
        case 7: body = .committed
        case 8: body = .cancelSender
        case 9: body = .cancelReceiver
        case 10:
            let offset = try reader.readBigEndian(UInt64.self)
            guard (1...ShareWire.fileLimit).contains(offset) else { throw .malformed }
            body = .progress(offset)
        default: throw .malformed
        }
        try reader.finish()
    }
}
