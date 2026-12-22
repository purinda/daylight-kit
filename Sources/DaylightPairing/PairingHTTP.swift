import Foundation

/// A bodyless GET as the Daylight host's request reader takes it: HTTP/1.1
/// with a Host header, printable ASCII, and nothing after the blank line.
enum HTTPRequest {
    static func get(_ path: String, _ query: [(String, String)], host: String, port: UInt16) -> Data {
        let target = query.isEmpty ? path : path + "?" + query.map { "\($0)=\(encode($1))" }.joined(separator: "&")
        return Data("GET \(target) HTTP/1.1\r\nHost: \(authority(host, port))\r\nConnection: close\r\n\r\n".utf8)
    }

    /// Percent-encodes every byte outside RFC 3986's unreserved characters.
    static func encode(_ value: String) -> String {
        escape(value, keeping: unreserved)
    }

    /// The Host header's value. An IPv6 address is bracketed with its zone
    /// escaped, as RFC 6874 asks. Any other host keeps RFC 3986's
    /// unreserved and sub-delimiter characters and escapes the rest, so the
    /// header stays printable ASCII.
    static func authority(_ host: String, _ port: UInt16) -> String {
        guard !host.contains(":") else { return "[\(host.replacingOccurrences(of: "%", with: "%25"))]:\(port)" }
        return "\(escape(host, keeping: unreserved.union(Set("!$&'()*+,;=".utf8)))):\(port)"
    }

    private static let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)

    private static func escape(_ value: String, keeping allowed: Set<UInt8>) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var text = [UInt8]()
        for byte in value.utf8 {
            if allowed.contains(byte) {
                text.append(byte)
            } else {
                text += [UInt8(ascii: "%"), hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]]
            }
        }
        return String(decoding: text, as: UTF8.self)
    }
}

/// Why one request got no usable reply. The pairing decides what each
/// means for the user, which depends on how far the exchange had got.
enum ExchangeError: Error, Equatable, Sendable {
    /// Nothing accepted the connection, it failed, or it ended before the
    /// whole reply arrived. Or this device had no way there but the mobile
    /// network, which is never used.
    case connection
    /// No whole reply arrived in time.
    case timedOut
    /// Local Network access is off for this app.
    case localNetworkDenied
    /// The TLS peer presented a certificate other than the pinned one.
    case pinRejected
    /// The reply is not one a Daylight host sends, or is too long.
    case invalidReply
    /// The task was cancelled.
    case cancelled
    /// This device could not set up its side of TLS.
    case setup
}

/// A response as the Daylight host writes one: a status line, headers with
/// a Content-Length, and exactly that many bytes of body.
struct HTTPResponse: Equatable, Sendable {
    let status: Int
    let body: Data

    /// The response in `data` once it is complete, or nil while more bytes
    /// are due. Throws ``ExchangeError/invalidReply`` for anything a host
    /// would not send, including bytes after the body and responses longer
    /// than `limit`.
    static func parse(_ data: Data, limit: Int) throws(ExchangeError) -> HTTPResponse? {
        guard data.count <= limit else { throw .invalidReply }
        guard let blank = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = data[data.startIndex..<blank.lowerBound]
        guard head.allSatisfy({ (0x20...0x7E).contains($0) || $0 == 0x0D || $0 == 0x0A }) else { throw .invalidReply }
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        guard lines.allSatisfy({ !$0.contains("\r") && !$0.contains("\n") }) else { throw .invalidReply }
        let start = lines[0].split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard start.count == 3, start[0] == "HTTP/1.1" || start[0] == "HTTP/1.0", start[1].utf8.count == 3,
              start[1].utf8.allSatisfy({ (0x30...0x39).contains($0) }), let status = Int(start[1]) else {
            throw .invalidReply
        }
        var length: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { throw .invalidReply }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "content-length":
                guard length == nil, (1...9).contains(value.utf8.count),
                      value.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { throw .invalidReply }
                length = Int(value)
            case "transfer-encoding":
                throw .invalidReply
            default:
                break
            }
        }
        guard let length else { throw .invalidReply }
        let received = data.endIndex - blank.upperBound
        guard length <= limit - (blank.upperBound - data.startIndex) else { throw .invalidReply }
        guard received >= length else { return nil }
        guard received == length else { throw .invalidReply }
        return HTTPResponse(status: status, body: Data(data[blank.upperBound...]))
    }
}
