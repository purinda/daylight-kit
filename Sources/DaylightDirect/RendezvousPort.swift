import Darwin
import Foundation
import Network

/// One socket, owned by one connection attempt. STUN must observe the same
/// local port that opens the peer path. Keep it for QUIC on iOS.
final class RendezvousPort {
    private var socket: Int32
    let local: NWEndpoint
    private let scope: InternetEndpoint.Scope

    init(scope: InternetEndpoint.Scope) throws(DirectConnectionError) {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw .unreachable }
        let address: IPv4Address = scope == .loopback ? .loopback : .any
        var name = Self.socketAddress(address, 0)
        var size = socklen_t(name.sin_len)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              Self.withAddress(&name, { bind(fd, $0, size) }) == 0,
              Self.withAddress(&name, { getsockname(fd, $0, &size) }) == 0,
              let port = NWEndpoint.Port(rawValue: UInt16(bigEndian: name.sin_port)), port != .any else {
            Darwin.close(fd)
            throw .unreachable
        }
        socket = fd
        local = .hostPort(host: .ipv4(address), port: port)
        self.scope = scope
    }

    deinit { close() }

    func close() {
        guard socket >= 0 else { return }
        Darwin.close(socket)
        socket = -1
    }

    func observe(at server: InternetEndpoint) async throws -> InternetEndpoint {
        let binding = try STUNBinding()
        return try await exchange(binding.request, with: server, every: .milliseconds(400),
                                  within: .seconds(5), failure: .unreachable) {
            try? binding.mappedEndpoint(in: $0, scope: self.scope)
        }
    }

    func punch(_ acceptance: InternetInvitation.Acceptance) async throws {
        let hello = acceptance.probe(from: .client)
        let expected = acceptance.probe(from: .host)
        let _: Void = try await exchange(hello, with: acceptance.peer, every: .milliseconds(150),
                                         within: .seconds(6), failure: .linkFailed) {
            $0 == expected ? () : nil
        }
        // The Mac might have sent its first packet before it saw ours.
        for _ in 0..<3 { try send(hello, to: acceptance.peer) }
    }

    /// Drop unrelated packets without resetting the deadline or allowing an
    /// unbounded receive loop to starve cancellation and retransmission.
    private func exchange<Value>(_ message: Data, with peer: InternetEndpoint, every interval: Duration,
                                 within timeout: Duration, failure: DirectConnectionError,
                                 accept: (Data) -> Value?) async throws -> Value {
        guard peer.scope == scope else { throw failure }
        var next = ContinuousClock.now
        let end = next + timeout
        while ContinuousClock.now < end {
            try Task.checkCancellation()
            if ContinuousClock.now >= next {
                try send(message, to: peer)
                next = .now + interval
            }
            for _ in 0..<16 {
                guard let packet = try receive(from: peer) else { break }
                if let value = accept(packet) { return value }
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw failure
    }

    private func send(_ message: Data, to peer: InternetEndpoint) throws(DirectConnectionError) {
        var name = Self.socketAddress(peer.address, peer.port)
        let size = socklen_t(name.sin_len)
        let written = message.withUnsafeBytes { buffer in
            Self.withAddress(&name) { sendto(socket, buffer.baseAddress, buffer.count, 0, $0, size) }
        }
        guard written == message.count || (written == -1 && [EINTR, EAGAIN, ENOBUFS].contains(errno))
        else { throw .unreachable }
    }

    /// nil when the receive queue is empty. An empty packet discards an
    /// unexpected source or oversize datagram and continues the batch.
    private func receive(from peer: InternetEndpoint) throws(DirectConnectionError) -> Data? {
        var source = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        var buffer = [UInt8](repeating: 0, count: 2049)
        let count = Self.withAddress(&source) { recvfrom(socket, &buffer, buffer.count, 0, $0, &size) }
        if count < 0 {
            guard errno == EAGAIN || errno == EINTR else { throw .unreachable }
            return nil
        }
        guard count < buffer.count, source.sin_family == AF_INET,
              source.sin_port == peer.port.bigEndian,
              withUnsafeBytes(of: source.sin_addr.s_addr, { peer.address.rawValue.elementsEqual($0) })
        else { return Data() }
        return Data(buffer.prefix(count))
    }

    /// Transfer ownership once. The connected socket only accepts packets
    /// from the endpoint authenticated by the paired Mac.
    func takeSocket(to peer: InternetEndpoint) throws(DirectConnectionError) -> Int32 {
        guard peer.scope == scope, socket >= 0 else { throw .unreachable }
        var address = Self.socketAddress(peer.address, peer.port)
        let size = socklen_t(address.sin_len)
        guard Self.withAddress(&address, { Darwin.connect(socket, $0, size) }) == 0 else { throw .unreachable }
        return releaseSocket()
    }

    func releaseSocket() -> Int32 {
        precondition(socket >= 0)
        defer { socket = -1 }
        return socket
    }

    private static func socketAddress(_ ip: IPv4Address, _ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = ip.rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return address
    }

    private static func withAddress<T>(_ address: inout sockaddr_in,
                                       _ action: (UnsafeMutablePointer<sockaddr>) -> T) -> T {
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, action) }
    }
}

/// The production name and port are fixed. A test server is always loopback.
enum STUNServer: Sendable {
    case cloudflare
    case loopback(UInt16)

    func resolve() async throws -> InternetEndpoint {
        switch self {
        case .loopback(let port):
            return try InternetEndpoint(.loopback, port: port, scope: .loopback)
        case .cloudflare:
            // A system lookup may outlive its caller. Keep it off cooperative
            // threads and let cancellation end the wait immediately.
            let (results, publisher) = AsyncStream<InternetEndpoint>.makeStream()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { publisher.finish() }
                if let server = Self.publicServer() { publisher.yield(server) }
            }
            for await endpoint in results { return endpoint }
            try Task.checkCancellation()
            throw DirectConnectionError.unreachable
        }
    }

    private static func publicServer() -> InternetEndpoint? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo("stun.cloudflare.com", nil, &hints, &list) == 0, let head = list else { return nil }
        defer { freeaddrinfo(head) }
        while let item = list?.pointee {
            list = item.ai_next
            guard item.ai_family == AF_INET, let ptr = item.ai_addr,
                  item.ai_addrlen >= MemoryLayout<sockaddr_in>.size else { continue }
            let ip = ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard let address = IPv4Address(withUnsafeBytes(of: ip) { Data($0) }),
                  let endpoint = try? InternetEndpoint(address, port: 3478) else { continue }
            return endpoint
        }
        return nil
    }
}
