import Foundation

/// Coordinates the ordered control stream and decoded pictures. The Mac
/// freezes input during the handoff too, until our confirmation reaches it.
final class DisplayFollowing: @unchecked Sendable {
    private struct Switch {
        let id: UInt8
        let serial: UInt32
        let previousFrame: UInt32?
        var deadline: ContinuousClock.Instant
        var firstFrame: UInt32?
        var revisedOptions: [DesktopDisplay]?
    }

    // Hold through notification so replacing or detaching the listener
    // waits for any callback. A callback may detach itself.
    private let turn = NSRecursiveLock()
    private let link: any MediaTransport
    private let now: @Sendable () -> ContinuousClock.Instant
    private var listener: (@Sendable (DesktopDisplays) -> Void)?
    private var requested = false
    private var stopped = false
    private var state = DesktopDisplays.empty
    private var serial: UInt32 = 0
    private var newest: UInt32?
    private var pending: Switch?

    init(link: any MediaTransport, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.link = link
        self.now = now
    }

    func follow(_ take: (@Sendable (DesktopDisplays) -> Void)?) {
        turn.withLock {
            guard !stopped else { return }
            listener = take
            guard let take else { return }
            if !requested { requested = link.send(DisplayMessage.request) }
            if state != .empty { take(state) }
        }
    }

    func choose(_ id: UInt8) -> Bool {
        turn.withLock {
            guard !stopped, pending == nil, id != state.active,
                  state.options.contains(where: { $0.id == id }) else { return false }
            serial = serial == .max ? 1 : serial + 1
            link.pauseInput(true)
            guard link.send(DisplayMessage.select(id, serial: serial)) else {
                link.pauseInput(false)
                return false
            }
            pending = Switch(id: id, serial: serial, previousFrame: newest, deadline: now() + .seconds(8))
            publish(DesktopDisplays(options: state.options, active: state.active, switching: id))
            return true
        }
    }

    func receive(_ message: DisplayMessage) {
        turn.withLock {
            guard requested, !stopped else { return }
            switch message {
            case .list(let list):
                // A list can shrink while switching. It cannot substitute
                // for a correlated result, or release input on its own.
                if pending != nil {
                    pending?.revisedOptions = list.options
                } else if state == .empty || list.active == state.active {
                    let failed = list.options.contains { $0.id == state.failed } ? state.failed : nil
                    publish(DesktopDisplays(options: list.options, active: list.active, failed: failed))
                }
            case .result(let id, let serial, let firstFrame):
                guard let request = pending, request.id == id, request.serial == serial,
                      request.firstFrame == nil, now() < request.deadline else { return }
                if let firstFrame {
                    if let previous = request.previousFrame, !firstFrame.isNewer(than: previous) { return }
                    pending?.firstFrame = firstFrame
                    confirmIfReady()
                } else {
                    finish(request, success: false)
                }
            }
        }
    }

    /// Called after the picture has been handed to the app. The control
    /// reply may come before or after the corresponding video datagrams.
    func decoded(_ number: UInt32) {
        turn.withLock {
            guard !stopped else { return }
            newest = number
            if pending != nil { confirmIfReady() }
        }
    }

    private func confirmIfReady() {
        guard let request = pending, let first = request.firstFrame, let newest,
              newest == first || newest.isNewer(than: first), now() < request.deadline else { return }
        finish(request, success: true)
    }

    private func finish(_ request: Switch, success: Bool) {
        let active = success ? request.id : state.active
        let options = request.revisedOptions ?? state.options
        // A contradictory list or unsent confirmation leaves input
        // suspended. Expire the choice now so we fail on the next check.
        guard options.contains(where: { $0.id == active }),
              !success || link.send(DisplayMessage.confirm(request.id, serial: request.serial)) else {
            pending?.deadline = now()
            return
        }
        pending = nil
        link.pauseInput(false)
        let failed = !success && options.contains { $0.id == request.id } ? request.id : nil
        publish(DesktopDisplays(options: options, active: active, failed: failed))
    }

    private func publish(_ update: DesktopDisplays) {
        guard state != update else { return }
        state = update
        listener?(update)
    }

    /// The receiver's existing timer bounds an unanswered choice. Never
    /// resume input if we don't know which desktop it would reach.
    func check(at now: ContinuousClock.Instant) -> Bool {
        turn.withLock { pending.map { now < $0.deadline } ?? true }
    }

    func stop() {
        turn.withLock {
            stopped = true
            listener = nil
            pending = nil
        }
    }
}
