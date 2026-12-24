import Darwin
import Foundation
import Network

/// Preserves the NAT mapping when Network.framework chooses a new local
/// port for a QUIC group. Only encrypted datagrams cross the loopback hop.
/// The public socket remains connected to exactly the signed peer, and
/// neither the account service nor another process participates.
final class MappedQUICPath: @unchecked Sendable {
    let endpoint: NWEndpoint
    private let sources: [DispatchSourceRead]
    private let queue = DispatchQueue(label: "app.daylight.kit.mapped", qos: .userInteractive)

    init(_ port: RendezvousPort, peer: InternetEndpoint) throws(DirectConnectionError) {
        let loopback = try RendezvousPort(scope: .loopback)
        endpoint = loopback.local
        let outside = try port.takeSocket(to: peer)
        let inside = loopback.releaseSocket()
        // A fresh descriptor for each direction, both managed by this
        // serial queue. No unbounded user-space buffers or work items.
        let outbound = DispatchSource.makeReadSource(fileDescriptor: inside, queue: queue)
        let inbound = DispatchSource.makeReadSource(fileDescriptor: outside, queue: queue)
        sources = [outbound, inbound]
        let pair = Pair(inside: inside)
        outbound.setEventHandler { pair.drain(from: inside, to: outside) }
        inbound.setEventHandler { pair.drain(from: outside, to: inside) }
        outbound.setCancelHandler { Darwin.close(inside) }
        inbound.setCancelHandler { Darwin.close(outside) }
        sources.forEach { $0.resume() }
    }

    deinit { sources.forEach { $0.cancel() } }

    /// Read sources share the same serial queue. The first QUIC Initial
    /// binds the private end to one local socket. Subsequent packets from
    /// any other socket are dropped by the kernel. TLS authenticates both
    /// devices exactly as it does when QUIC binds the public port itself.
    private final class Pair: @unchecked Sendable {
        let inside: Int32
        var localPort: in_port_t?
        var packet = [UInt8](repeating: 0, count: 65_536)

        init(inside: Int32) { self.inside = inside }

        func drain(from source: Int32, to target: Int32) {
            for _ in 0..<32 {
                var sender = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &sender) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(source, &packet, packet.count, 0, $0, &length)
                    }
                }
                guard count >= 0 else { return }
                guard count > 0 else { continue }
                if source == inside {
                    guard sender.sin_family == AF_INET, sender.sin_addr.s_addr == INADDR_LOOPBACK.bigEndian,
                          UInt16(bigEndian: sender.sin_port) >= 1024 else { continue }
                    // This also excludes other senders already queued before connect().
                    if let localPort, localPort != sender.sin_port { continue }
                }
                if localPort == nil {
                    guard source == inside, count >= 1200, packet[0] & 0xc0 == 0xc0 else { continue }
                    let result = withUnsafePointer(to: &sender) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.connect(inside, $0, length)
                        }
                    }
                    guard result == 0 else { continue }
                    localPort = sender.sin_port
                }
                // Both sockets are nonblocking. A full transmit queue is
                // packet loss, which QUIC handles without stalling input.
                _ = Darwin.send(target, packet, count, 0)
            }
        }
    }
}
