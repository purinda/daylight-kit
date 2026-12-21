import Foundation
import Testing
@testable import DaylightPairing

struct HostReplyTests {
    /// The anonymous `/serverinfo` fixture from the Daylight host's tests.
    static let serverInfo = Data("""
        <root status_code="200">
          <hostname>Büro &amp; &lt;Lab&gt;</hostname>
          <uniqueid>02468ace-1357-4bdf-bdef-0123456789ab</uniqueid>
          <LocalIP>127.0.0.1</LocalIP>
          <HttpsPort>47984</HttpsPort>
          <PairStatus>0</PairStatus>
          <appversion>7.1.431.-1</appversion>
          <ServerCodecModeSupport>1</ServerCodecModeSupport>
          <currentgame>0</currentgame>
          <state>SUNSHINE_SERVER_FREE</state>
        </root>

        """.utf8)

    private func reply(_ text: String) throws(ExchangeError) -> HostReply { try HostReply(Data(text.utf8)) }

    /// A `/serverinfo` reply that a test breaks in one way.
    private func serverInfo(id: String? = "02468ace-1357-4bdf-bdef-0123456789ab", port: String? = "47984",
                            status: String = "200") -> String {
        "<root status_code=\"\(status)\"><hostname>Mac</hostname>" + (id.map { "<uniqueid>\($0)</uniqueid>" } ?? "")
            + (port.map { "<HttpsPort>\($0)</HttpsPort>" } ?? "") + "</root>"
    }

    @Test func readsTheHostsServerInfo() throws {
        let info = try ServerInfo(HostReply(Self.serverInfo))
        #expect(info.name == "Büro & <Lab>")
        #expect(info.id == UUID(uuidString: "02468ace-1357-4bdf-bdef-0123456789ab"))
        #expect(info.httpsPort == 47984)
    }

    @Test func refusesServerInfoWithoutAUsablePort() throws {
        #expect(try ServerInfo(reply(serverInfo())).httpsPort == 47984)
        for port in ["0", "65536", "+1", "", "4798x", "047984", nil] {
            #expect(throws: ExchangeError.invalidReply) { try ServerInfo(reply(serverInfo(port: port))) }
        }
        #expect(throws: ExchangeError.invalidReply) { try ServerInfo(reply(#"<root status_code="200"/>"#)) }
        #expect(throws: ExchangeError.invalidReply) { try ServerInfo(reply(serverInfo(status: "401"))) }
    }

    @Test func readsTheHostsIDOnlyAsAUUID() throws {
        let id = UUID(uuidString: "02468ace-1357-4bdf-bdef-0123456789ab")
        #expect(try ServerInfo(reply(serverInfo(id: "02468ACE-1357-4BDF-BDEF-0123456789AB"))).id == id)
        let refused = ["", "Studio", "02468ace13574bdfbdef0123456789ab", "{02468ace-1357-4bdf-bdef-0123456789ab}",
                       " 02468ace-1357-4bdf-bdef-0123456789ab", "02468ace-1357-4bdf-bdef-0123456789ab ",
                       "02468ace-1357-4bdf-bdef-0123456789a", "02468ace-1357-4bdf-bdef-0123456789ag",
                       // Foundation reads a UUID up to a NUL, but no reply can hold one.
                       "02468ace-1357-4bdf-bdef-0123456789ab&#0;", nil]
        for bad in refused {
            #expect(throws: ExchangeError.invalidReply) { try ServerInfo(reply(serverInfo(id: bad))) }
        }
    }

    @Test func readsEachWayAPairingStepEnds() throws {
        let accepted = try reply(#"<root status_code="200"><paired>1</paired><plaincert>ab</plaincert></root>"#)
        #expect(try accepted.accepted().field("plaincert") == "ab")
        #expect(throws: PairingError.declined) {
            try reply(#"<root status_code="200"><paired>0</paired></root>"#).accepted()
        }
        #expect(throws: PairingError.expired) { try reply(#"<root status_code="408"/>"#).accepted() }
        #expect(throws: PairingError.busy) { try reply(#"<root status_code="409"/>"#).accepted() }
        for text in [#"<root status_code="401"/>"#, #"<root status_code="200"/>"#,
                     #"<root status_code="200"><paired>2</paired></root>"#,
                     #"<root status_code="200"><paired>1</paired><paired>1</paired></root>"#,
                     #"<root status_code="200"><paired><b>1</b></paired></root>"#] {
            #expect(throws: PairingError.unverified) { try reply(text).accepted() }
        }
    }

    @Test func skipsNestedElementsAndRepeatedFields() throws {
        let text = #"<root status_code="200"><a><b>1</b></a><c>1</c><c>2</c><paired>1</paired></root>"#
        let parsed = try reply(text)
        #expect(parsed.field("paired") == "1")
        #expect(parsed.field("a") == nil)
        #expect(parsed.field("b") == nil)
        #expect(parsed.field("c") == nil)
    }

    @Test func refusesDocumentsAHostNeverSends() {
        let cases = [
            "", "not xml", #"<root status_code="200">"#, #"<other status_code="200"/>"#, "<root/>",
            #"<root status_code="2000"/>"#, #"<root status_code="20a"/>"#,
            #"<!DOCTYPE root [<!ENTITY a "x">]><root status_code="200"><paired>&a;</paired></root>"#,
            #"<root status_code="200"><!-- note --><paired>1</paired></root>"#,
            #"<root status_code="200"><paired><![CDATA[1]]></paired></root>"#,
        ]
        for text in cases {
            #expect(throws: ExchangeError.invalidReply) { try reply(text) }
        }
    }
}
