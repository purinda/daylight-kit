import Foundation

/// A Daylight host's reply: an element named `root`, whose `status_code`
/// attribute gives the outcome, holding text elements. Deeper elements are
/// skipped. A reply with a document type, comment or CDATA section is
/// refused: a host never sends one, and entity expansion lives there.
struct HostReply: Equatable {
    let status: Int
    private let elements: [String: [String]]

    init(_ body: Data) throws(ExchangeError) {
        guard !body.isEmpty, body.range(of: Data("<!".utf8)) == nil else { throw .invalidReply }
        let reader = FlatReader()
        let parser = XMLParser(data: body)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), !reader.failed, let code = reader.status, (1...3).contains(code.utf8.count),
              code.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let status = Int(code) else {
            throw .invalidReply
        }
        self.status = status
        elements = reader.elements
    }

    /// The text of the one element directly under `root` named `name`, or
    /// nil if there is none or more than one.
    func field(_ name: String) -> String? {
        guard let values = elements[name], values.count == 1 else { return nil }
        return values[0]
    }

    /// The reply to a pairing step that the host went on with. Throws the
    /// error for each way the host ends an exchange: `paired` 0 when it
    /// refuses, status 408 when its deadline has passed, and 409 while it
    /// pairs with another device. Anything else breaks the protocol.
    func accepted() throws(PairingError) -> HostReply {
        switch status {
        case 200: break
        case 408: throw .expired
        case 409: throw .busy
        default: throw .unverified
        }
        switch field("paired") {
        case "1": return self
        case "0": throw .declined
        default: throw .unverified
        }
    }
}

/// What the host's anonymous `/serverinfo` says that pairing needs.
struct ServerInfo: Equatable {
    /// The longest `/serverinfo` reply read. A host's is under a kilobyte.
    static let limit = 16 * 1024

    /// The Mac's name. Nothing authenticates it: show it, but never trust it.
    let name: String
    /// The host's ID, which stays the same across its runs and addresses.
    /// Nothing authenticates it either: it only tells hosts apart.
    let id: UUID
    /// The port of the host's TLS listener, which confirms a pairing.
    let httpsPort: UInt16

    /// Refuses a reply without a name, whose `uniqueid` is not a UUID, or
    /// whose `HttpsPort` is missing, zero or not a port number.
    init(_ reply: HostReply) throws(ExchangeError) {
        guard reply.status == 200, let name = reply.field("hostname"),
              let uuid = reply.field("uniqueid").flatMap(UUID.init(uuidString:)), let port = reply.field("HttpsPort"),
              (1...5).contains(port.utf8.count), port.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
              let number = UInt16(port), number != 0 else { throw .invalidReply }
        self.name = name
        self.id = uuid
        httpsPort = number
    }
}

/// What a host's `/serverinfo` says over TLS to a device it trusts. Read
/// over a connection pinned to the Mac's certificate, all of it comes
/// from the Mac.
struct PairedServerInfo: Equatable {
    /// The Mac's name.
    let name: String
    /// The host's ID, as its anonymous `/serverinfo` gives it.
    let id: UUID
    /// The port of the host's TLS listener.
    let httpsPort: UInt16
    /// The one IPv4 address the host serves on, in network byte order.
    let localAddress: Data

    /// Refuses anything ``ServerInfo`` refuses, and a reply that does not
    /// say the host trusts this device (`PairStatus` 1), that is not from
    /// the version of the Daylight host this kit speaks
    /// (`DaylightHostVersion` 1), or whose `LocalIP` is not an IPv4 address
    /// as the host writes one.
    init(_ reply: HostReply) throws(ExchangeError) {
        let info = try ServerInfo(reply)
        guard reply.field("PairStatus") == "1", reply.field("DaylightHostVersion") == "1",
              let address = reply.field("LocalIP").flatMap(Self.ipv4) else { throw .invalidReply }
        name = info.name
        id = info.id
        httpsPort = info.httpsPort
        localAddress = address
    }

    /// Four decimal numbers from 0 to 255 without leading zeros, separated
    /// by dots: how the host writes its address.
    private static func ipv4(_ text: String) -> Data? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var address = Data()
        for part in parts {
            guard part.utf8.allSatisfy({ (0x30...0x39).contains($0) }), part == "0" || part.first != "0",
                  let byte = UInt8(part) else { return nil }
            address.append(byte)
        }
        return address
    }
}

private final class FlatReader: NSObject, XMLParserDelegate {
    private(set) var status: String?
    private(set) var elements: [String: [String]] = [:]
    private(set) var failed = false
    private var depth = 0
    private var name = ""
    private var text = ""
    private var leaf = true

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        depth += 1
        switch depth {
        case 1:
            guard elementName == "root" else { return stop(parser) }
            status = attributes["status_code"]
        case 2:
            name = elementName
            text = ""
            leaf = true
        default:
            leaf = false
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if depth == 2 { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName: String?) {
        if depth == 2, leaf { elements[name, default: []].append(text) }
        depth -= 1
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { stop(parser) }

    func parser(_ parser: XMLParser, resolveExternalEntityName name: String, systemID: String?) -> Data? {
        stop(parser)
        return nil
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: any Error) { failed = true }

    private func stop(_ parser: XMLParser) {
        failed = true
        parser.abortParsing()
    }
}
