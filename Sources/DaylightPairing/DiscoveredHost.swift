import Foundation

/// Why discovery could not report a host, or stopped.
public enum DiscoveryError: Error, Equatable, Sendable {
    /// The service is not one a Daylight host advertises: the wrong type or
    /// domain, or an instance name a host could not publish.
    case service
    /// The resolved target is not a usable host name or IP address.
    case host
    /// The resolved port is zero.
    case port
    /// The TXT record is malformed or larger than ``TXTRecord/maximumSize``.
    case txt
    /// Local Network access is off for this app.
    case denied
    /// Bonjour browsing failed for another reason.
    case failed
}

/// One service instance on one network interface, as browsing reports it.
public struct BonjourService: Sendable, Hashable {
    /// The instance name, which a Daylight host sets to the Mac's name.
    public let name: String
    public let type: String
    public let domain: String
    /// The network interface's index, or zero when browsing did not say.
    public let interface: UInt32

    public init(name: String, type: String = DiscoveredHost.serviceType, domain: String = "local.",
                interface: UInt32 = 0) {
        self.name = name
        self.type = type
        self.domain = domain
        self.interface = interface
    }
}

/// A Daylight host on the local network: a Mac that advertises
/// `_nvstream._tcp` while it hosts. Finding one proves nothing about it.
/// It stays untrusted until pairing pins its certificate.
public struct DiscoveredHost: Sendable, Hashable, Identifiable {
    /// The Bonjour service type a Daylight host advertises.
    public static let serviceType = "_nvstream._tcp"

    /// The instance name in lower case. It identifies the Mac across
    /// network interfaces and changes of address.
    public let id: String
    /// The Mac's name as its owner set it, with each run of white space or
    /// control characters made a single space. The host name if that
    /// leaves nothing.
    public let name: String
    /// A host name or an IP address, in lower case, without a trailing dot
    /// or IPv6 brackets. A link-local IPv6 address keeps its scope, as in
    /// `fe80::1%en0`.
    public let host: String
    /// The host's pairing port.
    public let port: UInt16
    public let txt: TXTRecord

    /// Checks and normalises one resolved service. `txt` is the TXT record
    /// in its wire form.
    public init(service: BonjourService, host: String, port: UInt16, txt: Data) throws(DiscoveryError) {
        // The host publishes 1 to 63 bytes with no NUL, as DNS-SD requires.
        guard Self.isLocalService(service), (1...63).contains(service.name.utf8.count),
              !service.name.utf8.contains(0) else { throw .service }
        guard let host = Self.normalized(host) else { throw .host }
        guard port != 0 else { throw .port }
        self.id = service.name.lowercased()
        self.name = Self.displayName(service.name) ?? host
        self.host = host
        self.port = port
        self.txt = try TXTRecord(txt)
    }

    /// A name made for display: each run of white space or control
    /// characters becomes one space, with none at either end. Nil if
    /// nothing is left.
    static func displayName(_ name: String) -> String? {
        let separators = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        let words = name.components(separatedBy: separators).filter { !$0.isEmpty }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    private static func isLocalService(_ service: BonjourService) -> Bool {
        func trimmed(_ value: String) -> String {
            value.hasSuffix(".") ? String(value.dropLast()).lowercased() : value.lowercased()
        }
        return trimmed(service.type) == serviceType && trimmed(service.domain) == "local"
    }

    private static func normalized(_ host: String) -> String? {
        var value = host.lowercased()
        if value.hasSuffix(".") { value.removeLast() }
        if value.contains(":") {
            if value.hasPrefix("["), value.hasSuffix("]") { value = String(value.dropFirst().dropLast()) }
            // Darwin's parser ignores anything after a "%", so the scope is
            // checked here: an interface name or index of 1 to 15 characters.
            let parts = value.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            var address = in6_addr()
            guard !value.utf8.contains(0), inet_pton(AF_INET6, String(parts[0]), &address) == 1 else { return nil }
            guard parts.count == 1 || ((1...15).contains(parts[1].utf8.count)
                && parts[1].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })) else { return nil }
            return value
        }
        guard !value.isEmpty, value.utf8.count <= 253 else { return nil }
        for label in value.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                  label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        }
        return value
    }
}
