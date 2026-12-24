import CryptoKit
import DaylightWire
import Foundation

/// An offered file and its flow-control window, including the small
/// amount of state needed to check replies crossing a local cancellation.
struct SendWindow {
    enum Phase { case opening, offered, sending, awaitingCommit }

    let id: UInt64
    var phase = Phase.opening
    var sent: UInt64 = 0
    var written: UInt64 = 0

    var hasCredit: Bool {
        phase == .sending && sent - written <= UInt64(ShareWire.window - ShareWire.chunkLimit)
    }

    mutating func receive(_ body: ShareFrame.Body) throws -> ShareTransfer.State? {
        switch body {
        case .accept where phase == .offered:
            phase = .sending
        case .decline where phase == .offered:
            return .declined
        case .cancelReceiver where phase != .opening:
            return .cancelled
        case .committed where phase == .awaitingCommit:
            return .done
        case .progress(let offset) where phase == .sending || phase == .awaitingCommit:
            guard written < offset, offset <= sent else { throw WireError.malformed }
            written = offset
        default:
            throw WireError.malformed
        }
        return nil
    }
}

/// A cancelled receiver still has to validate data already in flight.
/// This value holds no file, staging URL or buffered data.
struct ReceiveWindow {
    enum Phase { case offered, receiving, verified }

    let id: UInt64
    let size: UInt64
    var phase = Phase.offered
    var received: UInt64 = 0
    var reported: UInt64 = 0
    var hash = SHA256()

    mutating func receive(_ body: ShareFrame.Body) throws {
        switch body {
        case .chunk(let offset, let data):
            let count = UInt64(data.count)
            guard phase == .receiving, offset == received, count <= size - received,
                  received - reported + count <= UInt64(ShareWire.window) else { throw WireError.malformed }
            hash.update(data: data)
            received += count
        case .finish(let digest):
            guard phase == .receiving, received == size, Data(hash.finalize()) == digest else {
                throw WireError.malformed
            }
            phase = .verified
        case .cancelSender: break
        default: throw WireError.malformed
        }
    }
}

// These references stay on the session queue. Workers get only immutable
// file handles and values, and return to a particular transfer by ID.
final class Upload {
    var row: ShareTransfer
    var window: SendWindow
    let selection = ShareOpenRequest()
    var source: ShareSource?
    var reading = false
    var hash = SHA256()
    var lastActivity = ContinuousClock.now

    func cancelOpening() {
        if window.phase == .opening { selection.cancel() }
    }

    init(_ row: ShareTransfer, id: UInt64) {
        self.row = row
        window = SendWindow(id: id)
    }
}

final class Download {
    var row: ShareTransfer
    var window: ReceiveWindow
    var destination: ShareDestination?
    var writing = false
    var batch = Data()
    var written: UInt64 = 0
    var lastActivity = ContinuousClock.now

    init(_ row: ShareTransfer, id: UInt64, size: UInt64) {
        self.row = row
        window = ReceiveWindow(id: id, size: size)
    }
}
