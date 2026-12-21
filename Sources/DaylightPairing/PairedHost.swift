import Foundation

/// A Mac this device has paired with.
public struct PairedHost: Sendable, Hashable, Codable {
    /// The Mac's certificate, in DER. Later connections accept only a Mac
    /// that presents exactly this certificate.
    public let certificate: Data
    /// The pair ID of the Mac's certificate and this device's, as
    /// `PairID.derive(hostCertificate:clientCertificate:)` makes it.
    public let pairID: Data
    /// The Mac's host ID, which stays the same across its runs and
    /// addresses. Pairing reads it from the Mac over the pinned connection.
    public let hostID: UUID
    /// The Mac's name, as the Mac gave it over the pinned connection. Its
    /// owner chooses it, so it is for display.
    public let name: String
    /// Where this device last reached the Mac.
    public let address: HostAddress

    public init(certificate: Data, pairID: Data, hostID: UUID, name: String, address: HostAddress) {
        self.certificate = certificate
        self.pairID = pairID
        self.hostID = hostID
        self.name = name
        self.address = address
    }
}
