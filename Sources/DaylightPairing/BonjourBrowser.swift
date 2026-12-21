import Dispatch
import Foundation
import Network
import dnssd

/// Searches the local network for Daylight hosts. `NWBrowser` finds each
/// ``DiscoveredHost/serviceType`` instance on each interface, and DNS-SD
/// resolves its SRV and TXT records, listening for changes until the
/// instance goes away.
///
/// The app needs Local Network access and an `NSBonjourServices` entry for
/// `_nvstream._tcp`. Without access the search fails with
/// ``DiscoveryError/denied``.
public struct BonjourBrowser: HostBrowsing {
    public init() {}

    public func events() -> AsyncThrowingStream<BonjourEvent, any Error> {
        AsyncThrowingStream { continuation in
            let search = BonjourSearch(continuation)
            continuation.onTermination = { _ in search.stop() }
            search.start()
        }
    }
}

extension BonjourService {
    /// The services one `NWBrowser` result names: one per interface it was
    /// found on. Empty for any endpoint that is not a Bonjour service.
    static func services(_ endpoint: NWEndpoint, interfaces: [Int]) -> [BonjourService] {
        guard case let .service(name, type, domain, interface) = endpoint else { return [] }
        let indexes = interfaces.isEmpty ? [interface?.index ?? 0] : interfaces
        return indexes.compactMap { UInt32(exactly: $0) }.map {
            BonjourService(name: name, type: type, domain: domain, interface: $0)
        }
    }
}

/// Owns one browser and its resolutions. Everything after `start` runs on
/// `queue`, which DNS-SD also delivers on.
private final class BonjourSearch: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.daylight.kit.bonjour")
    private let continuation: AsyncThrowingStream<BonjourEvent, any Error>.Continuation
    private let browser: NWBrowser
    private var resolutions: [BonjourService: Resolution] = [:]
    private var stopped = false

    init(_ continuation: AsyncThrowingStream<BonjourEvent, any Error>.Continuation) {
        self.continuation = continuation
        browser = NWBrowser(for: .bonjour(type: DiscoveredHost.serviceType, domain: "local."), using: NWParameters())
    }

    func start() {
        browser.stateUpdateHandler = { [weak self] state in self?.update(state) }
        browser.browseResultsChangedHandler = { [weak self] _, changes in self?.apply(changes) }
        browser.start(queue: queue)
    }

    func stop() {
        queue.async { self.finish(nil) }
    }

    private func update(_ state: NWBrowser.State) {
        switch state {
        case .failed(let error):
            finish(Self.failure(error))
        case .waiting(let error) where Self.failure(error) == .denied:
            finish(.denied)
        default:
            break
        }
    }

    private static func failure(_ error: NWError) -> DiscoveryError {
        guard case .dns(let code) = error else { return .failed }
        switch Int(code) {
        case kDNSServiceErr_PolicyDenied, kDNSServiceErr_NotPermitted, kDNSServiceErr_NoAuth: return .denied
        default: return .failed
        }
    }

    private func apply(_ changes: Set<NWBrowser.Result.Change>) {
        guard !stopped else { return }
        for change in changes {
            switch change {
            case .added(let result):
                services(result).forEach(found)
            case .removed(let result):
                services(result).forEach(lost)
            case .changed(let old, let new, _):
                let before = Set(services(old)), after = Set(services(new))
                before.subtracting(after).forEach(lost)
                after.subtracting(before).forEach(found)
            case .identical:
                break
            @unknown default:
                break
            }
        }
    }

    private func services(_ result: NWBrowser.Result) -> [BonjourService] {
        BonjourService.services(result.endpoint, interfaces: result.interfaces.map(\.index))
    }

    private func found(_ service: BonjourService) {
        guard resolutions[service] == nil else { return }
        continuation.yield(.found(service))
        let resolution = Resolution(service) { [weak self] outcome in
            guard let self, !self.stopped, self.resolutions[service] != nil else { return }
            switch outcome {
            case .success(let target):
                self.continuation.yield(.resolved(service, host: target.host, port: target.port, txt: target.txt))
            case .failure:
                self.resolutions.removeValue(forKey: service)?.cancel()
                self.continuation.yield(.unresolved(service))
            }
        }
        resolutions[service] = resolution
        resolution.start(on: queue)
    }

    private func lost(_ service: BonjourService) {
        resolutions.removeValue(forKey: service)?.cancel()
        continuation.yield(.lost(service))
    }

    private func finish(_ error: DiscoveryError?) {
        guard !stopped else { return }
        stopped = true
        browser.cancel()
        resolutions.values.forEach { $0.cancel() }
        resolutions = [:]
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }
}

/// One DNS-SD resolve. DNS-SD borrows this object as its callback context,
/// so its owner keeps it until `cancel` has released the reference on the
/// same queue that delivers the callbacks.
private final class Resolution: @unchecked Sendable {
    struct Target {
        let host: String
        let port: UInt16
        let txt: Data
    }

    private let service: BonjourService
    private let report: (Result<Target, DiscoveryError>) -> Void
    private var reference: DNSServiceRef?

    init(_ service: BonjourService, report: @escaping (Result<Target, DiscoveryError>) -> Void) {
        self.service = service
        self.report = report
    }

    func start(on queue: DispatchQueue) {
        var ref: DNSServiceRef?
        let error = DNSServiceResolve(&ref, 0, service.interface, service.name, service.type, service.domain, {
            _, _, _, error, _, host, port, length, txt, context in
            guard let context else { return }
            let resolution = Unmanaged<Resolution>.fromOpaque(context).takeUnretainedValue()
            // DNS-SD leaves the other arguments undefined on failure.
            guard error == 0 else { return resolution.report(.failure(.failed)) }
            guard let host else { return }
            let record = txt.map { Data(bytes: $0, count: Int(length)) } ?? Data()
            resolution.report(.success(Target(host: String(cString: host), port: UInt16(bigEndian: port),
                                              txt: record)))
        }, Unmanaged.passUnretained(self).toOpaque())
        guard error == 0, let ref else { return report(.failure(.failed)) }
        guard DNSServiceSetDispatchQueue(ref, queue) == 0 else {
            DNSServiceRefDeallocate(ref)
            return report(.failure(.failed))
        }
        reference = ref
    }

    func cancel() {
        guard let reference else { return }
        self.reference = nil
        DNSServiceRefDeallocate(reference)
    }
}
