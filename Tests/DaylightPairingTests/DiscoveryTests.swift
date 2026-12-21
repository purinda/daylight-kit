import Foundation
import Network
import Testing
import dnssd
@testable import DaylightPairing

/// What a Daylight host publishes: its name, `_nvstream._tcp` in `local.`,
/// its pairing port and an empty TXT record, which DNS-SD sends as one
/// zero-length string.
private let emptyTXT = Data([0])

private func service(_ name: String = "Studio Mac", interface: UInt32 = 4) -> BonjourService {
    BonjourService(name: name, type: "_nvstream._tcp.", domain: "local.", interface: interface)
}

private func txt(_ entries: [String]) -> Data {
    entries.reduce(into: Data()) { record, entry in
        record.append(UInt8(entry.utf8.count))
        record.append(contentsOf: entry.utf8)
    }
}

private func host(_ name: String = "Studio Mac", at target: String = "Studio-Mac.local.",
                  port: UInt16 = 47989, txt record: Data = emptyTXT) throws -> DiscoveredHost {
    try DiscoveredHost(service: service(name), host: target, port: port, txt: record)
}

struct TXTRecordTests {
    @Test func emptyRecordsHaveNoFields() throws {
        #expect(try TXTRecord(Data()).fields.isEmpty)
        #expect(try TXTRecord(emptyTXT).fields.isEmpty)
        #expect(TXTRecord().fields.isEmpty)
    }

    @Test func parsesKeysValuesAndAttributes() throws {
        let record = try TXTRecord(txt(["Version=7", "flag", "empty=", "path=a=b"]))
        #expect(record.fields == ["version": "7", "flag": "", "empty": "", "path": "a=b"])
    }

    @Test func keepsTheFirstOfRepeatedKeysInAnyCase() throws {
        #expect(try TXTRecord(txt(["a=1", "A=2", "a=3"])).fields == ["a": "1"])
    }

    @Test func skipsEntriesTheRFCIgnoresOrThatAreNotText() throws {
        var record = txt(["=missing-key", "\u{1}k=control", "ok=1", ""])
        record.append(contentsOf: [3, UInt8(ascii: "b"), UInt8(ascii: "="), 0xFF])
        #expect(try TXTRecord(record).fields == ["ok": "1"])
    }

    @Test func rejectsTruncatedOrOversizedRecords() throws {
        #expect(throws: DiscoveryError.txt) { try TXTRecord(Data([5, UInt8(ascii: "a")])) }
        #expect(throws: DiscoveryError.txt) { try TXTRecord(txt(["a=1"]) + Data([2])) }
        #expect(try TXTRecord(Data(count: TXTRecord.maximumSize)).fields.isEmpty)
        #expect(throws: DiscoveryError.txt) { try TXTRecord(Data(count: TXTRecord.maximumSize + 1)) }
    }
}

struct DiscoveredHostTests {
    @Test func parsesWhatADaylightHostAdvertises() throws {
        let studio = try host()
        #expect(studio.id == "studio mac")
        #expect(studio.name == "Studio Mac")
        #expect(studio.host == "studio-mac.local")
        #expect(studio.port == 47989)
        #expect(studio.txt == TXTRecord())
        #expect(try host(txt: txt(["v=1"])).txt.fields == ["v": "1"])
    }

    @Test func collapsesWhiteSpaceAndControlsInTheName() throws {
        #expect(try host("  Studio\tMac\n\u{7}Pro ").name == "Studio Mac Pro")
        #expect(try host(" \t\u{1}").name == "studio-mac.local")
    }

    @Test func acceptsOnlyTheDaylightServiceInTheLocalDomain() throws {
        let address = "192.168.1.20"
        for (type, domain) in [("_nvstream._tcp", "local"), ("_NVSTREAM._TCP.", "LOCAL.")] {
            let named = BonjourService(name: "Mac", type: type, domain: domain)
            #expect(try DiscoveredHost(service: named, host: address, port: 1, txt: emptyTXT).name == "Mac")
        }
        for (type, domain) in [("_http._tcp.", "local."), ("_nvstream._udp.", "local."),
                               ("_nvstream._tcp.", "example.com.")] {
            let other = BonjourService(name: "Mac", type: type, domain: domain)
            #expect(throws: DiscoveryError.service) {
                try DiscoveredHost(service: other, host: address, port: 1, txt: emptyTXT)
            }
        }
    }

    @Test func rejectsInstanceNamesAHostCouldNotPublish() throws {
        #expect(try host(String(repeating: "m", count: 63)).name.count == 63)
        for name in ["", String(repeating: "m", count: 64), String(repeating: "é", count: 32), "Mac\0Pro"] {
            #expect(throws: DiscoveryError.service) { try host(name) }
        }
    }

    @Test func normalisesHostNamesAndAddresses() throws {
        let cases = ["192.168.1.20": "192.168.1.20", "[FE80::1]": "fe80::1", "fe80::1": "fe80::1",
                     "Büro-Mac.local.": "büro-mac.local", "mac_1.local": "mac_1.local",
                     "FE80::1%en0": "fe80::1%en0"]
        for (target, expected) in cases {
            #expect(try host(at: target).host == expected)
        }
    }

    @Test func rejectsUnusableHosts() throws {
        let long = String(repeating: "a", count: 63)
        for target in ["", ".", "-mac.local", "mac-.local", "a..b", "a b.local", String(repeating: "a", count: 64),
                       [long, long, long, String(repeating: "a", count: 62)].joined(separator: "."),
                       "fe80::zz", "fe80::1%", "fe80::1%en 0", "fe80::1%%en0", "fe80::1%abcdefghijklmnop",
                       "[fe80::1", "mac\0.local"] {
            #expect(throws: DiscoveryError.host) { try host(at: target) }
        }
    }

    @Test func rejectsPortZeroAndMalformedRecords() throws {
        #expect(throws: DiscoveryError.port) { try host(port: 0) }
        #expect(throws: DiscoveryError.txt) { try host(txt: Data([9])) }
    }
}

struct HostSearchTests {
    @Test func listsAHostOnceItResolves() throws {
        var search = HostSearch()
        let foundChanged = search.apply(.found(service()))
        #expect(!foundChanged && search.hosts.isEmpty)
        let resolvedChanged = search.apply(.resolved(service(), host: "Studio-Mac.local.", port: 47989,
                                                     txt: emptyTXT))
        #expect(resolvedChanged)
        #expect(search.hosts == [try host()])
    }

    @Test func prefersTheLowestInterfaceWhateverTheReplyOrder() throws {
        var search = HostSearch()
        let wired = service(interface: 4), wireless = service(interface: 7)
        search.apply(.found(wired))
        search.apply(.found(wireless))
        search.apply(.resolved(wireless, host: "192.168.1.20", port: 47989, txt: emptyTXT))
        search.apply(.resolved(wired, host: "10.0.0.20", port: 47989, txt: emptyTXT))
        #expect(search.hosts.map(\.host) == ["10.0.0.20"])
        let lostChanged = search.apply(.lost(wired))
        #expect(lostChanged)
        #expect(search.hosts.map(\.host) == ["192.168.1.20"])
    }

    @Test func listsEachEndpointOnceSortedByName() throws {
        var search = HostSearch()
        for (name, target) in [("Zed", "10.0.0.2"), ("alpha", "10.0.0.1"), ("Beta", "10.0.0.1")] {
            search.apply(.found(service(name)))
            search.apply(.resolved(service(name), host: target, port: 47989, txt: emptyTXT))
        }
        #expect(search.hosts.map(\.name) == ["alpha", "Zed"])
    }

    @Test func leavesOutServicesThatFailOrGoAway() throws {
        var search = HostSearch()
        search.apply(.found(service()))
        search.apply(.resolved(service(), host: "10.0.0.1", port: 47989, txt: emptyTXT))
        let lostChanged = search.apply(.lost(service()))
        #expect(lostChanged && search.hosts.isEmpty)

        search.apply(.found(service()))
        let unresolvedChanged = search.apply(.unresolved(service()))
        search.apply(.found(service("Bad")))
        let invalidChanged = search.apply(.resolved(service("Bad"), host: "-bad", port: 47989, txt: emptyTXT))
        #expect(!unresolvedChanged && !invalidChanged && search.hosts.isEmpty)

        // Finding a failed service again starts a fresh lookup.
        search.apply(.found(service()))
        let retriedChanged = search.apply(.resolved(service(), host: "10.0.0.1", port: 47989, txt: emptyTXT))
        #expect(retriedChanged)
        #expect(search.hosts.map(\.name) == ["Studio Mac"])
    }

    @Test func ignoresRepliesForServicesItHasNotFound() throws {
        var search = HostSearch()
        let resolvedChanged = search.apply(.resolved(service(), host: "10.0.0.1", port: 47989, txt: emptyTXT))
        let unresolvedChanged = search.apply(.unresolved(service()))
        #expect(!resolvedChanged && !unresolvedChanged && search.hosts.isEmpty)
    }

    @Test func followsAServiceThatResolvesAgain() throws {
        var search = HostSearch()
        search.apply(.found(service()))
        search.apply(.resolved(service(), host: "10.0.0.1", port: 47989, txt: emptyTXT))
        let foundAgainChanged = search.apply(.found(service()))
        let movedChanged = search.apply(.resolved(service(), host: "10.0.0.9", port: 47989, txt: emptyTXT))
        #expect(!foundAgainChanged && movedChanged)
        #expect(search.hosts.map(\.host) == ["10.0.0.9"])
    }

    @Test func reportsDeniedAccessUntilBrowsingIsReady() {
        var search = HostSearch()
        let readyFirst = search.apply(.ready)
        #expect(!readyFirst && !search.accessDenied)
        let denied = search.apply(.denied)
        let deniedAgain = search.apply(.denied)
        #expect(denied && !deniedAgain && search.accessDenied)
        let ready = search.apply(.ready)
        let readyAgain = search.apply(.ready)
        #expect(ready && !readyAgain && !search.accessDenied)
    }

    @Test func listsNothingWhileAccessIsDenied() throws {
        var search = HostSearch()
        search.apply(.found(service()))
        search.apply(.resolved(service(), host: "10.0.0.1", port: 47989, txt: emptyTXT))
        #expect(search.hosts.map(\.name) == ["Studio Mac"])

        let denied = search.apply(.denied)
        #expect(denied && search.hosts.isEmpty)
        // Nothing reported while access is denied reaches the list.
        let found = search.apply(.found(service("Office Mac")))
        let resolved = search.apply(.resolved(service("Office Mac"), host: "10.0.0.2", port: 47989, txt: emptyTXT))
        #expect(!found && !resolved && search.hosts.isEmpty)

        // Hosts come back only as browsing finds them again.
        search.apply(.ready)
        #expect(search.hosts.isEmpty)
        let resolvedEarly = search.apply(.resolved(service(), host: "10.0.0.1", port: 47989, txt: emptyTXT))
        #expect(!resolvedEarly && search.hosts.isEmpty)
        search.apply(.found(service()))
        search.apply(.resolved(service(), host: "10.0.0.1", port: 47989, txt: emptyTXT))
        #expect(search.hosts.map(\.name) == ["Studio Mac"])
    }
}

private struct ScriptedBrowser: HostBrowsing {
    let script: [BonjourEvent]
    var failure: DiscoveryError?

    func events() -> AsyncThrowingStream<BonjourEvent, any Error> {
        AsyncThrowingStream { continuation in
            script.forEach { continuation.yield($0) }
            if let failure { continuation.finish(throwing: failure) } else { continuation.finish() }
        }
    }
}

struct HostBrowsingTests {
    @Test func streamsEachChangeUntilTheSearchEnds() async throws {
        let other = service("Office Mac", interface: 4)
        let browser = ScriptedBrowser(script: [
            .found(service()), .resolved(service(), host: "10.0.0.1", port: 47989, txt: emptyTXT),
            .found(other), .unresolved(other), .lost(service()),
        ])
        var lists: [[String]] = []
        for try await search in browser.updates() { lists.append(search.hosts.map(\.name)) }
        #expect(lists == [["Studio Mac"], []])
    }

    @Test func streamsDeniedAccessAndItsRecovery() async throws {
        // The Local Network alert is up, the user allows access, then a Mac appears.
        let browser = ScriptedBrowser(script: [
            .denied, .ready, .found(service()), .resolved(service(), host: "10.0.0.1", port: 47989, txt: emptyTXT),
        ])
        var updates: [(Bool, [String])] = []
        for try await search in browser.updates() { updates.append((search.accessDenied, search.hosts.map(\.name))) }
        #expect(updates.map(\.0) == [true, false, false])
        #expect(updates.map(\.1) == [[], [], ["Studio Mac"]])
    }

    @Test func endsWithTheSearchFailure() async throws {
        let browser = ScriptedBrowser(script: [.found(service())], failure: .denied)
        await #expect(throws: DiscoveryError.denied) {
            for try await _ in browser.updates() {}
        }
    }

    @Test func waitsOutDeniedAccessAndEndsOnlyWhenBrowsingFails() {
        func dns(_ code: Int) -> NWError { .dns(DNSServiceErrorType(code)) }
        #expect(BonjourBrowser.reaction(to: .ready) == .access(denied: false))
        for code in [kDNSServiceErr_PolicyDenied, kDNSServiceErr_NotPermitted, kDNSServiceErr_NoAuth] {
            #expect(BonjourBrowser.reaction(to: .waiting(dns(code))) == .access(denied: true))
            #expect(BonjourBrowser.reaction(to: .failed(dns(code))) == .fail(.denied))
        }
        #expect(BonjourBrowser.reaction(to: .waiting(.posix(.ENETDOWN))) == .none)
        #expect(BonjourBrowser.reaction(to: .waiting(dns(kDNSServiceErr_Unknown))) == .none)
        #expect(BonjourBrowser.reaction(to: .failed(.posix(.ENETDOWN))) == .fail(.failed))
        #expect(BonjourBrowser.reaction(to: .setup) == .none)
        #expect(BonjourBrowser.reaction(to: .cancelled) == .none)
    }

    @Test func mapsABrowserResultToOneServicePerInterface() {
        let endpoint = NWEndpoint.service(name: "Studio Mac", type: "_nvstream._tcp", domain: "local.", interface: nil)
        #expect(BonjourService.services(endpoint, interfaces: [7, 4]).map(\.interface) == [7, 4])
        #expect(BonjourService.services(endpoint, interfaces: []) == [BonjourService(name: "Studio Mac",
                                                                                     type: "_nvstream._tcp")])
        #expect(BonjourService.services(.hostPort(host: "10.0.0.1", port: 47989), interfaces: [4]).isEmpty)
    }
}
