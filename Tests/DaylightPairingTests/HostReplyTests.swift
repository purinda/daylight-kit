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

    /// The `/serverinfo` fixture from the Daylight host's tests for a device
    /// it trusts.
    static let pairedServerInfo = """
        <root status_code="200">
          <hostname>Büro &amp; &lt;Lab&gt;</hostname>
          <uniqueid>02468ace-1357-4bdf-bdef-0123456789ab</uniqueid>
          <LocalIP>127.0.0.1</LocalIP>
          <HttpsPort>47984</HttpsPort>
          <PairStatus>1</PairStatus>
          <DaylightHostVersion>1</DaylightHostVersion>
          <appversion>7.1.431.-1</appversion>
          <ServerCodecModeSupport>1</ServerCodecModeSupport>
          <currentgame>1</currentgame>
          <state>SUNSHINE_SERVER_BUSY</state>
        </root>

        """

    private func reply(_ text: String) throws(ExchangeError) -> HostReply { try HostReply(Data(text.utf8)) }

    /// A `/serverinfo` reply that a test breaks in one way.
    private func serverInfo(id: String? = "02468ace-1357-4bdf-bdef-0123456789ab", port: String? = "47984",
                            localIP: String? = "127.0.0.1", status: String = "200") -> String {
        "<root status_code=\"\(status)\"><hostname>Mac</hostname>" + (id.map { "<uniqueid>\($0)</uniqueid>" } ?? "")
            + (port.map { "<HttpsPort>\($0)</HttpsPort>" } ?? "")
            + (localIP.map { "<LocalIP>\($0)</LocalIP>" } ?? "") + "</root>"
    }

    @Test func readsTheHostsServerInfo() throws {
        let info = try ServerInfo(HostReply(Self.serverInfo))
        #expect(info.name == "Büro & <Lab>")
        #expect(info.id == UUID(uuidString: "02468ace-1357-4bdf-bdef-0123456789ab"))
        #expect(info.httpsPort == 47984)
        #expect(info.localAddress == Data([127, 0, 0, 1]))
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

    /// The paired fixture with `old` replaced by `new`.
    private func pairedInfo(replacing old: String, with new: String) throws(ExchangeError) -> PairedServerInfo {
        #expect(Self.pairedServerInfo.contains(old), "the fixture has no \(old)")
        return try PairedServerInfo(reply(Self.pairedServerInfo.replacingOccurrences(of: old, with: new)))
    }

    @Test func readsWhatAMacTellsADeviceItTrusts() throws {
        let info = try PairedServerInfo(reply(Self.pairedServerInfo))
        #expect(info.name == "Büro & <Lab>")
        #expect(info.id == UUID(uuidString: "02468ace-1357-4bdf-bdef-0123456789ab"))
        #expect(info.httpsPort == 47984)
        #expect(info.localAddress == Data([127, 0, 0, 1]))
        // The anonymous reply never says the host trusts the device.
        #expect(throws: ExchangeError.invalidReply) { try PairedServerInfo(HostReply(Self.serverInfo)) }
    }

    @Test func refusesAReplyThatDoesNotSayTheMacTrustsThisDevice() {
        let changes = [
            ("<PairStatus>1</PairStatus>", "<PairStatus>0</PairStatus>"),
            ("<PairStatus>1</PairStatus>", "<PairStatus>01</PairStatus>"),
            ("<PairStatus>1</PairStatus>", ""),
            ("<DaylightHostVersion>1</DaylightHostVersion>", "<DaylightHostVersion>2</DaylightHostVersion>"),
            ("<DaylightHostVersion>1</DaylightHostVersion>", ""),
            ("<LocalIP>127.0.0.1</LocalIP>", ""),
            // What the anonymous reply needs, it needs too.
            (#"status_code="200""#, #"status_code="401""#),
            ("<uniqueid>02468ace-1357-4bdf-bdef-0123456789ab</uniqueid>", ""),
            ("<HttpsPort>47984</HttpsPort>", "<HttpsPort>0</HttpsPort>"),
        ]
        for (old, new) in changes {
            #expect(throws: ExchangeError.invalidReply, "\(old) to \(new)") { try pairedInfo(replacing: old, with: new) }
        }
    }

    @Test func readsTheMacsAddressOnlyAsTheHostWritesIt() throws {
        // Each reply gives the address the Mac serves on, and both read it
        // the same way.
        func addresses(_ text: String) throws(ExchangeError) -> [Data] {
            [try ServerInfo(reply(serverInfo(localIP: text))).localAddress,
             try pairedInfo(replacing: "<LocalIP>127.0.0.1</LocalIP>", with: "<LocalIP>\(text)</LocalIP>").localAddress]
        }
        #expect(try addresses("192.168.31.7") == [Data([192, 168, 31, 7]), Data([192, 168, 31, 7])])
        #expect(try addresses("0.10.100.255") == [Data([0, 10, 100, 255]), Data([0, 10, 100, 255])])
        for text in ["", "localhost", "::1", "127.0.0", "127.0.0.1.1", "127..0.1", "127.0.0.", "127.0.0.256",
                     "127.0.0.01", "127.0.0.0001", "127.0.0.-1", "127.0.0.+1", " 127.0.0.1", "127.0.0.1 ",
                     "0x7f.0.0.1", "127.1", "１２７.0.0.1"] {
            #expect(throws: ExchangeError.invalidReply, "\(text)") { try ServerInfo(reply(serverInfo(localIP: text))) }
            #expect(throws: ExchangeError.invalidReply, "\(text)") {
                try pairedInfo(replacing: "<LocalIP>127.0.0.1</LocalIP>", with: "<LocalIP>\(text)</LocalIP>")
            }
        }
        #expect(throws: ExchangeError.invalidReply) { try ServerInfo(reply(serverInfo(localIP: nil))) }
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
