import Foundation
import Testing
@testable import DaylightPairing

struct PairingHTTPTests {
    @Test func writesTheRequestTheHostReads() {
        let request = HTTPRequest.get("/pair", [("uniqueid", "0123456789abcdef"), ("phrase", "getservercert"),
                                                ("salt", "00ff")], host: "192.168.1.20", port: 47989)
        #expect(String(decoding: request, as: UTF8.self)
            == "GET /pair?uniqueid=0123456789abcdef&phrase=getservercert&salt=00ff HTTP/1.1\r\n"
            + "Host: 192.168.1.20:47989\r\nConnection: close\r\n\r\n")
        #expect(String(decoding: HTTPRequest.get("/serverinfo", [], host: "mac.local", port: 1), as: UTF8.self)
            == "GET /serverinfo HTTP/1.1\r\nHost: mac.local:1\r\nConnection: close\r\n\r\n")
    }

    @Test func escapesQueryValuesAndHosts() {
        #expect(HTTPRequest.encode("a b&c=d/é~-._") == "a%20b%26c%3Dd%2F%C3%A9~-._")
        #expect(HTTPRequest.authority("büro-mac.local", 47989) == "b%C3%BCro-mac.local:47989")
        #expect(HTTPRequest.authority("fe80::1%en0", 47989) == "[fe80::1%25en0]:47989")
        #expect(HTTPRequest.authority("10.0.0.1", 80) == "10.0.0.1:80")
    }

    /// The bytes the host's control listener writes for a reply.
    private func hostResponse(_ body: String, status: String = "200 OK") -> Data {
        Data(("HTTP/1.1 \(status)\r\nContent-Type: application/xml; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n" + body).utf8)
    }

    @Test func readsAResponseOnceItIsComplete() throws {
        let body = #"<root status_code="200"><paired>1</paired></root>"#
        let data = hostResponse(body)
        for count in 0..<data.count {
            #expect(try HTTPResponse.parse(data.prefix(count), limit: 1024) == nil)
        }
        #expect(try HTTPResponse.parse(data, limit: 1024) == HTTPResponse(status: 200, body: Data(body.utf8)))
        #expect(try HTTPResponse.parse(hostResponse("", status: "400 Bad Request"), limit: 1024)
            == HTTPResponse(status: 400, body: Data()))
    }

    @Test func refusesResponsesAHostNeverSends() throws {
        let body = "<root/>"
        let valid = String(decoding: hostResponse(body), as: UTF8.self)
        let cases = [
            valid + "x",
            valid.replacingOccurrences(of: "HTTP/1.1 200", with: "HTTP/2 200"),
            valid.replacingOccurrences(of: "HTTP/1.1 200", with: "HTTP/1.1 20"),
            valid.replacingOccurrences(of: "Content-Length: 7", with: "Content-Length: +7"),
            valid.replacingOccurrences(of: "Content-Length: 7", with: "Content-Length: 7\r\nContent-Length: 7"),
            valid.replacingOccurrences(of: "Content-Length: 7\r\n", with: ""),
            valid.replacingOccurrences(of: "Connection: close", with: "Transfer-Encoding: chunked"),
            valid.replacingOccurrences(of: "no-store", with: "nö-store"),
            valid.replacingOccurrences(of: "Cache-Control: no-store", with: "no colon"),
            valid.replacingOccurrences(of: "Content-Length: 7", with: "Content-Length: 2000"),
        ]
        for text in cases {
            #expect(throws: ExchangeError.invalidReply) { try HTTPResponse.parse(Data(text.utf8), limit: 1024) }
        }
        #expect(throws: ExchangeError.invalidReply) {
            try HTTPResponse.parse(Data(valid.utf8), limit: Data(valid.utf8).count - 1)
        }
    }
}
