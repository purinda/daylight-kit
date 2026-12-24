import DaylightDirect
import Foundation

/// Snapshot of one file transfer. IDs are local to a desktop, never reused,
/// and unique across sending and receiving even if both peers offer file 1.
public struct ShareTransfer: Sendable, Equatable, Identifiable {
    public enum Direction: Sendable { case sending, receiving }
    public enum State: Sendable, Equatable {
        case moving(Double)
        case done, cancelled, failed, declined
    }

    public let id: Int
    public let name: String
    public let direction: Direction
    public internal(set) var state: State
    /// Only a fully verified, published download has a URL.
    public internal(set) var savedAt: URL?
}

/// Sharing has its own lifetime. Losing it never ends the desktop.
public enum ShareUpdate: Sendable, Equatable {
    case permissions(SharingDirections)
    case transfer(ShareTransfer)
    case textFromMac(String)
    case unreachable
    case stopped
}
