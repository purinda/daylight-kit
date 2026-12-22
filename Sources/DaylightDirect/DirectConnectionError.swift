/// Why a direct connection to a paired Mac could not be made.
public enum DirectConnectionError: Error, Equatable, Sendable {
    /// This device has no way to the Mac's address, as when Wi-Fi is off or
    /// nothing has that address. The mobile network is never a way there.
    case unreachable
    /// Local Network access is off for this app.
    case localNetworkDenied
    /// Nothing at the address answered the request to connect. If the Mac
    /// has just proved that it is there, as `PairedHostCheck` in
    /// DaylightPairing has it do, it heard the request and refused, or is
    /// too old to hear one.
    ///
    /// A Mac refuses in silence and gives no reason. It does so when its
    /// owner has turned off connections from this device, when its Allowed
    /// Local IP is another device's, when its clock and this device's differ
    /// by more than a minute, and when it no longer knows this device.
    case noAnswer
    /// The Mac answered, but no connection to it could be opened that proved
    /// both ends.
    case linkFailed
    /// This device could not use its own key.
    case failed
    /// The task was cancelled.
    case cancelled
}
