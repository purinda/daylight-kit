import Foundation

/// What browsing and resolving report about one service instance on one
/// network interface.
public enum BonjourEvent: Sendable, Equatable {
    case found(BonjourService)
    case lost(BonjourService)
    /// The service's SRV and TXT records: where to connect, and its fields
    /// in wire form. A service can resolve again when its records change.
    case resolved(BonjourService, host: String, port: UInt16, txt: Data)
    case unresolved(BonjourService)
}

/// A source of Bonjour events for ``DiscoveredHost/serviceType``.
/// ``BonjourBrowser`` searches the local network. Tests and previews can
/// supply their own.
public protocol HostBrowsing: Sendable {
    /// Starts a search that runs until the stream is cancelled. The stream
    /// fails with ``DiscoveryError/denied`` or ``DiscoveryError/failed``.
    func events() -> AsyncThrowingStream<BonjourEvent, any Error>
}

extension HostBrowsing {
    /// The hosts found so far, as a new list each time it changes. See
    /// ``HostSearch`` for how events become the list.
    public func hosts() -> AsyncThrowingStream<[DiscoveredHost], any Error> {
        let events = events()
        return AsyncThrowingStream { continuation in
            let task = Task {
                var search = HostSearch()
                do {
                    for try await event in events {
                        if search.apply(event) { continuation.yield(search.hosts) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Turns Bonjour events into the list of hosts to show: one entry per Mac,
/// sorted by name.
///
/// A Mac advertising on several interfaces is listed once, through the
/// lowest interface index that resolved, whatever order the replies came
/// in. Losing one interface leaves the others. Two instances that resolve
/// to the same host and port are listed once. A service that fails to
/// resolve, or resolves to something a Daylight host would not advertise,
/// is left out until it is found again.
public struct HostSearch: Sendable {
    private struct Key: Hashable {
        let instance: String
        let interface: UInt32

        init(_ service: BonjourService) {
            instance = service.name.lowercased()
            interface = service.interface
        }
    }

    private enum Lookup: Sendable {
        case pending, resolved(DiscoveredHost), failed

        var isFailed: Bool {
            if case .failed = self { true } else { false }
        }
    }

    private var lookups: [Key: Lookup] = [:]
    public private(set) var hosts: [DiscoveredHost] = []

    public init() {}

    /// Applies one event and reports whether ``hosts`` changed.
    @discardableResult
    public mutating func apply(_ event: BonjourEvent) -> Bool {
        switch event {
        case .found(let service):
            let key = Key(service)
            if let lookup = lookups[key], !lookup.isFailed { return false }
            lookups[key] = .pending
        case .lost(let service):
            lookups[Key(service)] = nil
        case .resolved(let service, let host, let port, let txt):
            let key = Key(service)
            guard lookups[key] != nil else { return false }
            do {
                lookups[key] = .resolved(try DiscoveredHost(service: service, host: host, port: port, txt: txt))
            } catch {
                lookups[key] = .failed
            }
        case .unresolved(let service):
            let key = Key(service)
            guard lookups[key] != nil else { return false }
            lookups[key] = .failed
        }
        return refresh()
    }

    private mutating func refresh() -> Bool {
        var byInstance: [String: DiscoveredHost] = [:]
        for (key, lookup) in lookups.sorted(by: { $0.key.interface > $1.key.interface }) {
            if case .resolved(let host) = lookup { byInstance[key.instance] = host }
        }
        var endpoints = Set<String>()
        let sorted = byInstance.values.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
        let listed = sorted.filter { endpoints.insert("\($0.host) \($0.port)").inserted }
        guard listed != hosts else { return false }
        hosts = listed
        return true
    }
}
