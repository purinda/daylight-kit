/// Why pairing did not finish, told apart as far as the protocol allows.
///
/// Some causes look the same from this device, so they share a case, and
/// each case lists what it covers. Show nothing for ``cancelled``: it means
/// the user left.
public enum PairingError: Error, Equatable, Sendable {
    /// Nothing that speaks Daylight's pairing protocol answered at the
    /// address: nothing accepted the connection, nothing replied in time,
    /// or the reply was not a Daylight host's. Also when the host that
    /// answered is not the Mac that pairing named, and when the address does
    /// not lead straight to the Mac: it is an IPv6 address, which no Mac
    /// serves on, a name that leads to this device, or the Mac serves on an
    /// address other than the one that answered, as behind a router that
    /// forwards to it. Either way the Mac's owner was not asked for the PIN.
    case noHost
    /// The Mac answered at first, then stopped answering, or the connection
    /// failed before pairing finished.
    case unreachable
    /// The Mac turned the request down. The protocol gives no reason, so
    /// besides its owner choosing Decline this covers the Mac refusing more
    /// than five requests in a minute, the Mac stopping hosting or
    /// forgetting this device while the request waited, and the Mac ending
    /// the exchange after its owner approved.
    case declined
    /// Nobody answered the request on the Mac within
    /// ``PairingClient/approvalWindow``, or the Mac's own deadline for the
    /// rest of the exchange passed.
    case expired
    /// The Mac is busy pairing with another device.
    case busy
    /// The Mac's proof of the PIN does not match the PIN this device
    /// showed, as when the PIN was mistyped on the Mac. A device in
    /// between that does not know the PIN looks the same.
    case wrongPIN
    /// The Mac could not be verified: its certificate is unusable, the
    /// secret it signed does not verify with that certificate, its TLS
    /// listener presented another certificate, a reply broke the protocol,
    /// or, once paired, it did not confirm over TLS that it trusts this
    /// device, with the same ID and TLS port, the address that answered,
    /// and the host version this kit speaks.
    case unverified
    /// Local Network access is off for this app.
    case localNetworkDenied
    /// This device could not make random bytes or use its own key.
    case failed
    /// The task was cancelled.
    case cancelled
}
