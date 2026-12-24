import DaylightDirect
import DaylightWire
import Foundation
import Network

/// One already authenticated, ordered stream from a direct session. Read
/// exactly the requested number of bytes or report failure.
protocol ShareStream: Sendable {
    func read(_ count: Int, then: @escaping @Sendable (Data?) -> Void)
    func write(_ data: Data, then: @escaping @Sendable (Bool) -> Void)
    func close()
}

extension ShareStream {
    func receive(_ then: @escaping @Sendable (Data?) -> Void) {
        read(4) { header in
            guard let header, let count = try? ShareWire.length(of: header) else { return then(nil) }
            read(count, then: then)
        }
    }

    func send(_ body: Data, then: @escaping @Sendable (Bool) -> Void) {
        var writer = ByteWriter(capacity: 4 + body.count)
        writer.appendBigEndian(UInt32(body.count))
        writer.append(body)
        write(writer.data, then: then)
    }
}

struct DirectShareStream: ShareStream {
    let connection: NWConnection

    func read(_ count: Int, then: @escaping @Sendable (Data?) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, ended, error in
            guard !ended, error == nil, let data, data.count == count else { return then(nil) }
            then(data)
        }
    }

    func write(_ data: Data, then: @escaping @Sendable (Bool) -> Void) {
        connection.send(content: data, completion: .contentProcessed { then($0 == nil) })
    }

    func close() {
        connection.forceCancel()
    }
}
