import Foundation

/// What a host says about itself before it proves anything: the ID and
/// name in its anonymous `/serverinfo`, read where the address leads
/// straight to it. Nothing authenticates them. Show the name, and use the
/// ID only to tell hosts apart, never as proof that the host is a Mac this
/// device paired with.
public struct HostClaim: Sendable, Hashable {
    /// The ID the host gives. A Mac gives the same one across its runs and
    /// addresses, but any host can give any ID.
    public let id: UUID
    /// The name the host gives, made for display: each run of white space
    /// or control characters becomes one space. The address it answered at
    /// if that leaves nothing.
    public let name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

/// What answered a check against this device's pairings.
public enum CheckedHost: Sendable, Hashable {
    /// One of the paired Macs, which proved it over a connection pinned to
    /// its certificate: its pairing, with the name the Mac now gives and
    /// where it answered. Save it in place of the stored one.
    case paired(PairedHost)
    /// A host that isn't one of the paired Macs, or that gives a paired
    /// Mac's ID without proving it, as a Mac that no longer trusts this
    /// device does: what it says about itself. It can be offered for
    /// pairing, which pins its certificate.
    case unpaired(HostClaim)
}
