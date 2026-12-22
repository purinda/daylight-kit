import Darwin
import Foundation
import os
@testable import DaylightAccount

/// A server on 127.0.0.1 that reads each request and hangs up without an
/// answer, so that a test sees what a real connection reports.
final class HangingUpServer: Sendable {
    let origin: CoordinatorOrigin
    private let descriptor: Int32
    private let log = OSAllocatedUnfairLock(initialState: 0)

    /// How many requests arrived whole.
    var requests: Int { log.withLock { $0 } }

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 4) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard descriptor >= 0, bound else {
            close(descriptor)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.descriptor = descriptor
        origin = try CoordinatorOrigin(URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))")!)
        Thread.detachNewThread { [log] in
            while case let connection = accept(descriptor, nil, nil), connection >= 0 {
                if Self.readRequest(connection) { log.withLock { $0 += 1 } }
                close(connection)
            }
        }
    }

    /// Stops listening, so that the port refuses connections.
    func stop() {
        shutdown(descriptor, SHUT_RDWR)
        close(descriptor)
    }

    /// Reads a request's head and as much body as it says. False if the
    /// other end closed before that.
    private static func readRequest(_ connection: Int32) -> Bool {
        var request = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            if let head = request.range(of: Data("\r\n\r\n".utf8)) {
                let lines = String(decoding: request[..<head.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let length = lines.lazy.compactMap { line -> Int? in
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
                    return Int(parts[1].trimmingCharacters(in: .whitespaces))
                }.first ?? 0
                if request.count - head.upperBound >= length { return true }
            }
            let count = read(connection, &buffer, buffer.count)
            guard count > 0 else { return false }
            request.append(buffer, count: count)
        }
    }
}
