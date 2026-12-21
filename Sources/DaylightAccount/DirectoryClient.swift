import Foundation

/// A short-lived directory hint: a Mac on this account that is hosting now.
/// Neither field is evidence that a device is paired or may connect.
public struct AccountHost: Identifiable, Decodable, Equatable, Sendable {
    public let id: UUID
    public let name: String

    private enum CodingKeys: String, CodingKey { case id, name }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let rawID = try fields.decode(String.self, forKey: .id)
        let name = try fields.decode(String.self, forKey: .name)
        guard let id = Self.parse(id: rawID), Self.valid(name: name) else { throw AccountError.invalidHost }
        self.id = id
        self.name = name
    }

    /// Accepts only the hyphenated form the coordinator issues.
    static func parse(id raw: String) -> UUID? {
        guard raw.utf8.count == 36, let id = UUID(uuidString: raw), valid(id: id) else { return nil }
        return id
    }

    static func valid(id: UUID) -> Bool {
        let value = id.uuidString
        return value != "00000000-0000-0000-0000-000000000000" && value != "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"
    }

    /// The same UTF-8 and Unicode limits as the coordinator: 1 to 128 bytes,
    /// no surrounding white space, no control or bidirectional formatting.
    static func valid(name: String) -> Bool {
        let scalars = name.unicodeScalars
        guard (1...128).contains(name.utf8.count),
              scalars.first?.properties.isWhitespace == false,
              scalars.last?.properties.isWhitespace == false else { return false }
        return !scalars.contains {
            $0.properties.generalCategory == .control ||
                (0x2028...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value)
        }
    }
}

/// The directory queued a wake request. It is dropped if the host does not
/// collect it within `expiresIn`.
public struct ConnectionRequestReceipt: Equatable, Sendable {
    public let id: UUID
    public let expiresIn: Duration
}

/// The account directory, as a client device uses it: list the hosting
/// Macs and ask one of them to start a direct connection. One credential per
/// device. The coordinator decides account membership.
public final class DirectoryClient: Sendable {
    public static let connectionPayloadSizes = 1...512
    static let maximumBytes = 16 * 1024
    static let largestDirectory = 32

    let endpoint: URL
    private let token: SessionToken
    private let onUnauthorized: @Sendable () -> Void
    private let transport: CoordinatorTransport
    private let pause: @Sendable (Duration) async throws -> Void
    private let random: @Sendable () -> Double

    /// `onUnauthorized` runs when the coordinator refuses the session, so the
    /// app can ask the person to sign in again.
    public convenience init(origin: CoordinatorOrigin, token: SessionToken,
                            onUnauthorized: @escaping @Sendable () -> Void = {}) {
        self.init(origin: origin, token: token, protocols: [], pause: { try await Task.sleep(for: $0) },
                  random: { Double.random(in: 0...1) }, onUnauthorized: onUnauthorized)
    }

    /// Tests supply URL protocols and a clock. Neither changes any check.
    init(origin: CoordinatorOrigin, token: SessionToken, protocols: [AnyClass],
         pause: @escaping @Sendable (Duration) async throws -> Void, random: @escaping @Sendable () -> Double,
         onUnauthorized: @escaping @Sendable () -> Void = {}) {
        endpoint = origin.endpoint("v1/hosts")
        self.token = token
        self.onUnauthorized = onUnauthorized
        self.pause = pause
        self.random = random
        transport = CoordinatorTransport(requestTimeout: 5, resourceTimeout: 8, maximumBytes: Self.maximumBytes,
                                         protocols: protocols)
    }

    /// The Macs on this account that are hosting now. One attempt: the list
    /// refreshes often enough that a retry would only delay the next one.
    public func hosts() async throws -> [AccountHost] {
        do {
            let reply = try await transport.send(URLRequest(url: endpoint), token: token, accepting: [200],
                                                 onUnauthorized: onUnauthorized)
            return try Self.decodeHosts(reply.body)
        } catch {
            throw CoordinatorTransport.surfaced(error)
        }
    }

    /// Queues a signed wake request for the host listed as `host`. Retries
    /// are idempotent: until a request expires, the directory answers the
    /// same payload from the same device with the same id.
    ///
    /// A cancelled caller returns at once. A receipt that arrives as it is
    /// cancelled is either returned, for the caller to withdraw, or withdrawn
    /// here, so no request stays queued for a caller that has gone.
    public func requestConnection(to host: UUID, payload: Data) async throws -> ConnectionRequestReceipt {
        guard AccountHost.valid(id: host) else { throw AccountError.invalidHost }
        guard Self.connectionPayloadSizes.contains(payload.count) else { throw AccountError.invalidPayload }
        var request = URLRequest(url: requestsURL(for: host))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        request.httpBody = try encoder.encode(["request": payload.base64EncodedString()])
        return try await retrying { try await self.queue(request, for: host) }
    }

    /// Withdraws a request this device sent. A host that already collected it
    /// keeps its copy: withdrawing only stops further delivery. Unknown and
    /// expired ids succeed without effect.
    public func cancelConnectionRequest(_ id: UUID, to host: UUID) async throws {
        guard AccountHost.valid(id: host) else { throw AccountError.invalidHost }
        guard AccountHost.valid(id: id) else { throw AccountError.invalidRequest }
        var request = URLRequest(url: requestsURL(for: host).appending(path: id.uuidString.lowercased()))
        request.httpMethod = "DELETE"
        _ = try await retrying {
            try await self.transport.send(request, token: self.token, accepting: [204],
                                          onUnauthorized: self.onUnauthorized)
        }
    }

    /// One attempt to queue a request. Cancelling the exchange would not
    /// unsend a POST the directory may already have queued, and would lose
    /// the id that withdraws it, so the exchange runs apart from its caller.
    private func queue(_ request: URLRequest, for host: UUID) async throws -> ConnectionRequestReceipt {
        try Task.checkCancellation()
        let handoff = Handoff<ConnectionRequestReceipt>()
        Task { [self] in
            let result: Result<ConnectionRequestReceipt, Error>
            do {
                let reply = try await transport.send(request, token: token, accepting: [202],
                                                     onUnauthorized: onUnauthorized)
                result = .success(try Self.decodeReceipt(reply.body))
            } catch {
                result = .failure(error)
            }
            if handoff.deliver(result), case .success(let receipt) = result {
                try? await cancelConnectionRequest(receipt.id, to: host)
            }
        }
        return try await withTaskCancellationHandler {
            try await handoff.value()
        } onCancel: {
            handoff.abandon()
        }
    }

    private func requestsURL(for host: UUID) -> URL {
        endpoint.appending(path: host.uuidString.lowercased()).appending(path: "requests")
    }

    private func retrying<T>(_ operation: () async throws -> T) async throws -> T {
        let policy = RetryPolicy.interactive
        var attempt = 1
        while true {
            do {
                return try await operation()
            } catch {
                guard attempt < policy.attempts,
                      let delay = policy.delay(after: error, attempt: attempt, random: random())
                else { throw CoordinatorTransport.surfaced(error) }
                try await pause(delay)
                attempt += 1
            }
        }
    }

    private struct Directory: Decodable { let hosts: [AccountHost] }

    private struct Receipt: Decodable {
        let id: String
        let expiresIn: Int
        private enum CodingKeys: String, CodingKey { case id, expiresIn = "expires_in" }
    }

    /// Rejects the whole list if any entry is malformed or repeated.
    static func decodeHosts(_ data: Data) throws(AccountError) -> [AccountHost] {
        guard data.count <= maximumBytes else { throw .responseTooLarge }
        guard let directory = try? JSONDecoder().decode(Directory.self, from: data),
              directory.hosts.count <= largestDirectory,
              Set(directory.hosts.map(\.id)).count == directory.hosts.count else { throw .invalidResponse }
        return directory.hosts
    }

    static func decodeReceipt(_ data: Data) throws(AccountError) -> ConnectionRequestReceipt {
        guard data.count <= maximumBytes,
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              let id = AccountHost.parse(id: receipt.id),
              (1...300).contains(receipt.expiresIn) else { throw .invalidResponse }
        return ConnectionRequestReceipt(id: id, expiresIn: .seconds(receipt.expiresIn))
    }
}
