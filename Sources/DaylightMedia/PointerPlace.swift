import Foundation

/// Where the Mac's pointer is, as ``DesktopMedia/followPointer(_:)`` has
/// the Mac say. The Mac says it on the control stream:
///
///     0     version (1)
///     1     kind (5)
///     2     1 if the pointer is on the display in the picture, else 0
///     3..<5 how far across the picture it is, in 65,535ths
///     5..<7 how far down the picture it is, in 65,535ths
///
/// Integers are big-endian. Both distances mean nothing while the pointer
/// is on another display. Bytes after these are for later versions. The
/// README says when a Mac sends one.
public enum PointerPlace: Equatable, Sendable {
    /// On the display in the picture: `x` runs from 0 at the picture's left
    /// edge to 1 at its right, and `y` from 0 at its top to 1 at its bottom.
    /// The picture includes any black beside the display in it. The place is
    /// the point that the pointer clicks.
    case shown(x: Double, y: Double)
    /// On another of the Mac's displays, which the picture doesn't show.
    case elsewhere

    private static let kind: UInt8 = 5
    private static let size = 7

    /// Nil for any other message, and for one that no Mac sends. Neither
    /// may end a desktop.
    init?(_ message: Data) {
        guard message.count >= Self.size else { return nil }
        let (version, kind, isShown, across, down) = message.withUnsafeBytes {
            ($0[0], $0[1], $0[2], $0.bigEndian(UInt16.self, at: 3), $0.bigEndian(UInt16.self, at: 5))
        }
        guard version == MediaMessage.version, kind == Self.kind else { return nil }
        switch isShown {
        case 0: self = .elsewhere
        case 1: self = .shown(x: Double(across) / Double(UInt16.max), y: Double(down) / Double(UInt16.max))
        default: return nil
        }
    }
}

/// Who hears where the Mac's pointer is, and whether the Mac is to say.
final class PointerFollowing: @unchecked Sendable {
    /// Held while a place is handed over, so that nobody hears of another
    /// once ``follow(_:asking:)`` has returned. `take` may change who hears
    /// from inside itself.
    private let turn = NSRecursiveLock()
    private var take: (@Sendable (PointerPlace) -> Void)?

    private var latest: DesktopCursor?
    private var cursorListener: (@Sendable (DesktopCursor) -> Void)?
    private var stopped = false

    func followCursor(_ listener: (@Sendable (DesktopCursor) -> Void)?) {
        turn.withLock {
            guard !stopped else { return }
            cursorListener = listener
            if let latest { listener?(latest) }
        }
    }

    func came(_ cursor: DesktopCursor) {
        turn.withLock {
            guard !stopped else { return }
            let moved = latest?.place != cursor.place
            latest = cursor
            if moved { take?(cursor.place) }
            cursorListener?(cursor)
        }
    }

    /// Gives `take` the places from now on, in place of whoever heard them
    /// before, and has `link` tell the Mac to begin or, for nil, to stop. The
    /// Mac hears it in the order that this is called.
    func follow(_ take: (@Sendable (PointerPlace) -> Void)?, asking link: any MediaTransport) {
        turn.withLock {
            guard !stopped, take != nil || self.take != nil else { return }
            self.take = take
            if let latest { take?(latest.place) }
            else { link.send(MediaMessage.pointerPlaces(wanted: take != nil).bytes) }
        }
    }

    func came(_ place: PointerPlace) {
        turn.withLock { if latest == nil { take?(place) } }
    }

    /// The desktop has ended.
    func stop() {
        turn.withLock {
            stopped = true
            take = nil
            latest = nil
            cursorListener = nil
        }
    }
}
