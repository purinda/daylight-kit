import Darwin
import DaylightIdentity
import Foundation
import Network

/// The UDP port on 127.0.0.1 where a Daylight host hears requests, written
/// from the host's `LocalWakeSocket` and `LocalWakeService`. It checks
/// nothing itself: the test decides what to send back to each datagram.
final class SyntheticWakePort: @unchecked Sendable {
    /// One datagram that arrived, read by its places alone.
    struct Arrival: Sendable {
        let wire: Data
        /// The port it came from.
        let source: UInt16
        /// How many different requests have arrived, with this one.
        let request: Int
        /// How many times this request has arrived, with this one.
        let copy: Int

        var hostID: Data { Data(wire[36..<52]) }
        var nonce: Data { Data(wire[52..<68]) }
    }

    let port: UInt16
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "SyntheticWakePort")
    private let reader: any DispatchSourceRead
    private let closed: AsyncStream<Void>
    // Belongs to `queue`.
    private var arrivals: [Arrival] = []

    /// Sends back, in order, what `answers` returns for each arrival.
    init(_ answers: @escaping @Sendable (Arrival) -> [Data]) throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard descriptor >= 0, bound, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            close(descriptor)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
        reader = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        let completion: AsyncStream<Void>.Continuation
        (closed, completion) = AsyncStream.makeStream()
        reader.setCancelHandler {
            close(descriptor)
            completion.finish()
        }
        reader.setEventHandler { [weak self] in self?.read(answers) }
        reader.activate()
    }

    deinit { reader.cancel() }

    /// Wait until the UDP port is available for the QUIC listener.
    func stop() async {
        reader.cancel()
        for await _ in closed {}
    }

    /// Every datagram that arrived, in order.
    var received: [Arrival] { queue.sync { arrivals } }

    private func read(_ answers: (Arrival) -> [Data]) {
        var sender = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var bytes = [UInt8](repeating: 0, count: 2048)
        let count = withUnsafeMutablePointer(to: &sender) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(descriptor, &bytes, bytes.count, 0, $0, &length)
            }
        }
        guard count >= 0 else { return }
        let wire = Data(bytes.prefix(count)), before = Set(arrivals.map(\.wire))
        let arrival = Arrival(wire: wire, source: UInt16(bigEndian: sender.sin_port),
                              request: before.union([wire]).count,
                              copy: arrivals.count { $0.wire == wire } + 1)
        arrivals.append(arrival)
        for answer in answers(arrival) {
            _ = answer.withUnsafeBytes { answer in
                withUnsafePointer(to: &sender) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(descriptor, answer.baseAddress, answer.count, 0, $0, length)
                    }
                }
            }
        }
    }
}

extension PeerSigner {
    /// A host's answer naming `port`, laid out here without the kit's code.
    /// It answers `arrival` unless it names another host or nonce.
    func answer(_ arrival: SyntheticWakePort.Arrival, port: UInt16, hostID: Data? = nil,
                nonce: Data? = nil) throws -> Data {
        let body = (hostID ?? arrival.hostID) + (nonce ?? arrival.nonce)
            + Data([UInt8(port >> 8), UInt8(port & 0xFF)]) + Data(count: 30)
        return Data("DLA1".utf8) + body + (try sign(body, for: .answer))
    }
}
