import Foundation

/// A Mac this device has paired with.
public struct PairedHost: Sendable, Hashable, Codable {
    /// The Mac's certificate, in DER. Later connections accept only a Mac
    /// that presents exactly this certificate.
    public let certificate: Data
    /// The pair ID of the Mac's certificate and this device's, as
    /// `PairID.derive(hostCertificate:clientCertificate:)` makes it.
    public let pairID: Data
    /// The Mac's name as it gave it while pairing. Nothing authenticates
    /// the name, so it is for display only.
    public let name: String

    public init(certificate: Data, pairID: Data, name: String) {
        self.certificate = certificate
        self.pairID = pairID
        self.name = name
    }
}
