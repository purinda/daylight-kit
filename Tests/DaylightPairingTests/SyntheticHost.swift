import CommonCrypto
import CryptoKit
import Foundation
import Network
import Security

/// The pairing side of a Daylight host on 127.0.0.1, written from the
/// host's `HostPairing`, `ControlListener` and `HostRequestListener`. It
/// runs the whole exchange with its own arithmetic, so it shares no code
/// with the client it tests, and a test can make it go wrong in one chosen
/// way. Like the host, it trusts the devices it has paired with, and tells
/// them more in `/serverinfo` over TLS.
final class SyntheticHost: @unchecked Sendable {
    /// What makes a host the same Mac across its runs and addresses: its
    /// key, its certificate and its ID.
    struct Mac {
        let key: SecKey
        let certificate: Data
        let id: String

        /// A new Mac, with the ID from the host's fixtures unless `id` says
        /// otherwise.
        static func make(id: String = "02468ace-1357-4bdf-bdef-0123456789ab") throws -> Mac {
            let (key, der) = try TestCertificates.rsa(bits: 2048)
            return Mac(key: key, certificate: der, id: id)
        }
    }

    /// The host's replies, named for the request each answers.
    enum Step: Sendable, Equatable {
        case serverInfo, certificate, challenge, secret, proof, confirm
        /// `/serverinfo` over TLS.
        case pairedServerInfo
    }

    enum Fault: Sendable {
        /// Answers `step` with this XML instead.
        case body(Step, String)
        /// Answers `step` with these bytes, then closes the connection.
        case raw(Step, Data)
        /// Answers `step` with its XML changed by this function.
        case rewrite(Step, @Sendable (String) -> String)
        /// Answers `step` with this HTTP status instead of 200 OK.
        case status(Step, String)
        /// Signs its pairing secret with a key other than its certificate's.
        case secretSignedByAnotherKey
        /// Picks a pairing secret whose signature starts with a zero byte and
        /// sends that signature without it: 255 bytes, which the system still
        /// verifies against the certificate's 2048-bit key.
        case signatureWithoutLeadingZero
        /// Its TLS listener presents a certificate other than the one it sent.
        case anotherTLSCertificate
    }

    enum Event: Sendable, Equatable {
        /// A pairing request is waiting for the Mac's owner.
        case held
        /// The waiting request's connection sent more or ended, withdrawing it.
        case withdrawn
        /// `/unpair` ended an exchange.
        case unpaired
        /// The TLS request finished pairing this client certificate.
        case trusted(Data)
    }

    private struct Client {
        let id: String
        let der: Data
        let key: SecKey
        let signature: Data
    }

    private enum State {
        case idle
        case waiting(Client, salt: Data, connection: NWConnection)
        case certificate(Client, key: Data)
        case challenge(Client, key: Data, challenge: Data, secret: Data)
        case proof(Client, challenge: Data, digest: Data)
        case confirm(Client)
    }

    let certificate: Data
    /// The host's ID, which `/serverinfo` gives.
    let id: String
    /// The host's ID, as pairing names the Mac to pair with.
    var hostID: UUID { UUID(uuidString: id)! }
    private(set) var httpPort: UInt16 = 0
    private(set) var httpsPort: UInt16 = 0
    private let queue = DispatchQueue(label: "SyntheticHost")
    private let fault: Fault?
    private let secretKey: SecKey
    /// The secret every exchange uses, if a fault needs a particular one.
    private let chosenSecret: Data?
    private let http: NWListener
    private let https: NWListener
    // Everything below belongs to `queue`.
    private var state = State.idle
    private var events: [Event] = []
    private var paths: [String] = []
    private var authorities: [String] = []
    private var waiters: [(id: UUID, event: Event, continuation: CheckedContinuation<Void, any Error>)] = []
    /// The waits whose task was cancelled before they reached `waiters`.
    private var cancelledWaits: Set<UUID> = []
    /// The certificates of the devices this host trusts.
    private var trusted: Set<Data>
    /// Every client certificate that reached the TLS listener, in order.
    private var offered: [Data] = []

    /// A host that is `mac`, or a new Mac, and that already trusts the
    /// devices with these certificates.
    init(fault: Fault? = nil, mac: Mac? = nil, trusting devices: [Data] = []) async throws {
        let mac = try mac ?? Mac.make()
        let (key, der) = (mac.key, mac.certificate)
        self.fault = fault
        certificate = der
        id = mac.id
        trusted = Set(devices)
        if case .secretSignedByAnotherKey = fault {
            secretKey = try TestCertificates.rsa(bits: 2048).key
        } else {
            secretKey = key
        }
        if case .signatureWithoutLeadingZero = fault {
            chosenSecret = Self.secret(whoseSignatureStartsWithZero: key)
        } else {
            chosenSecret = nil
        }
        var presented = (key: key, der: der)
        if case .anotherTLSCertificate = fault { presented = try TestCertificates.rsa(bits: 2048) }
        let identity = try Self.identity(presented.key, presented.der)
        // The TLS listener asks the host, which does not exist yet.
        let verifier = Verifier()
        http = try NWListener(using: Self.parameters(nil))
        https = try NWListener(using: Self.parameters(Self.tls(identity, queue: queue) { leaf in
            verifier.host?.receive(leaf) ?? false
        }))
        verifier.host = self
        httpPort = try await start(http, secure: false)
        httpsPort = try await start(https, secure: true)
    }

    func stop() {
        http.cancel()
        https.cancel()
    }

    /// Stops trusting a device, as the Mac's owner can.
    func forget(_ device: Data) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                trusted.remove(device)
                continuation.resume()
            }
        }
    }

    /// Answers the waiting request as the Mac's owner would: Pair with
    /// `pin`, or Decline with nil.
    func decide(pin: String?) {
        queue.async { [self] in
            guard case .waiting(let client, let salt, let connection) = state else { return }
            guard let pin else {
                state = .idle
                return reply(.certificate, Self.paired(false), on: connection)
            }
            let key = Data(SHA256.hash(data: salt + Data(pin.utf8)).prefix(16))
            state = .certificate(client, key: key)
            let pem = Self.hex(Data(Self.pem(certificate).utf8))
            reply(.certificate, "<root status_code=\"200\"><paired>1</paired><plaincert>\(pem)</plaincert></root>",
                  on: connection)
        }
    }

    /// Returns once `event` has happened. Throws `CancellationError` if the
    /// waiting task is cancelled first, so a test whose event never comes
    /// fails at its time limit instead of holding up the whole run.
    func wait(for event: Event) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async { [self] in
                    if events.contains(event) { return continuation.resume() }
                    guard cancelledWaits.remove(id) == nil else {
                        return continuation.resume(throwing: CancellationError())
                    }
                    waiters.append((id, event, continuation))
                }
            }
        } onCancel: {
            queue.async { [self] in
                guard let index = waiters.firstIndex(where: { $0.id == id }) else {
                    cancelledWaits.insert(id)
                    return
                }
                waiters.remove(at: index).continuation.resume(throwing: CancellationError())
            }
        }
    }

    /// Everything that has happened, in order.
    func history() async -> [Event] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: events) }
        }
    }

    /// The path of each request read, in order.
    func requests() async -> [String] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: paths) }
        }
    }

    /// Every client certificate that reached the TLS listener, in order,
    /// whether or not the host accepted it.
    func clientCertificates() async -> [Data] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: offered) }
        }
    }

    /// The Host header of each request read, in order.
    func hostHeaders() async -> [String] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: authorities) }
        }
    }

    /// Whether no exchange is under way or waiting.
    func isIdle() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard case .idle = state else { return continuation.resume(returning: false) }
                continuation.resume(returning: true)
            }
        }
    }

    // MARK: Connections

    private static func parameters(_ tls: NWProtocolTLS.Options?) -> NWParameters {
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        return parameters
    }

    private static func tls(_ identity: SecIdentity, queue: DispatchQueue,
                            permits: @escaping @Sendable (Data) -> Bool) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_local_identity(security, sec_identity_create(identity)!)
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        // As the host does: every connection presents its certificate again.
        sec_protocol_options_set_tls_resumption_enabled(security, false)
        sec_protocol_options_set_tls_tickets_enabled(security, false)
        sec_protocol_options_set_peer_authentication_required(security, true)
        sec_protocol_options_set_verify_block(security, { _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue())
            guard let leaf = (chain as? [SecCertificate])?.first else { return complete(false) }
            complete(permits(SecCertificateCopyData(leaf) as Data))
        }, queue)
        return options
    }

    private static func identity(_ key: SecKey, _ der: Data) throws -> SecIdentity {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let identity = SecIdentityCreate(nil, certificate, key) else { throw CocoaError(.coderInvalidValue) }
        return identity
    }

    private func start(_ listener: NWListener, secure: Bool) async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection, secure: secure) }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error), .waiting(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    private func accept(_ connection: NWConnection, secure: Bool) {
        connection.start(queue: queue)
        read(connection, secure: secure, buffer: Data())
    }

    private func read(_ connection: NWConnection, secure: Bool, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) {
            [weak self] data, _, ended, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard error == nil, buffer.count <= 16 * 1024 else { return connection.cancel() }
            guard let blank = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                return ended ? connection.cancel() : read(connection, secure: secure, buffer: buffer)
            }
            guard blank.upperBound == buffer.endIndex, let request = Request(buffer[..<blank.lowerBound]) else {
                return send(Self.response("400 Bad Request", ""), on: connection)
            }
            handle(request, on: connection, secure: secure, ended: ended)
        }
    }

    private func handle(_ request: Request, on connection: NWConnection, secure: Bool, ended: Bool) {
        let query = request.query
        paths.append(request.path)
        authorities.append(request.host ?? "")
        switch request.path {
        case "/serverinfo" where !secure:
            let body = "<root status_code=\"200\"><hostname>Studio Mac</hostname>"
                + "<uniqueid>\(id)</uniqueid><LocalIP>127.0.0.1</LocalIP>"
                + "<HttpsPort>\(httpsPort)</HttpsPort><PairStatus>0</PairStatus></root>"
            reply(.serverInfo, body, on: connection)
        case "/serverinfo":
            // As the host does, check the peer again, in case the Mac forgot
            // it after its handshake.
            guard let peer = Self.peerCertificate(connection), permitsTLS(peer) else { return connection.cancel() }
            guard trusted.contains(peer) else {
                return reply(.pairedServerInfo, "<root status_code=\"401\"/>", on: connection)
            }
            let body = "<root status_code=\"200\"><hostname>Studio Mac</hostname>"
                + "<uniqueid>\(id)</uniqueid><LocalIP>127.0.0.1</LocalIP>"
                + "<HttpsPort>\(httpsPort)</HttpsPort><PairStatus>1</PairStatus>"
                + "<DaylightHostVersion>1</DaylightHostVersion></root>"
            reply(.pairedServerInfo, body, on: connection)
        case "/unpair" where !secure:
            if let id = query["uniqueid"], id == client?.id {
                // As the host's clearPending does, answer a waiting request.
                if case .waiting(_, _, let held) = state { reply(nil, Self.paired(false), on: held) }
                state = .idle
                record(.unpaired)
            }
            reply(nil, Self.paired(false), on: connection)
        case "/pair" where !secure && query["phrase"] == "getservercert":
            hold(query, on: connection, ended: ended)
        case "/pair":
            let (step, body) = advance(query, peer: secure ? Self.peerCertificate(connection) : nil)
            reply(step, body, on: connection)
        default:
            reply(nil, "<root status_code=\"404\"/>", on: connection)
        }
    }

    private func reply(_ step: Step?, _ body: String, on connection: NWConnection) {
        switch fault {
        case .body(let faulty, let replacement) where faulty == step:
            send(Self.response("200 OK", replacement), on: connection)
        case .raw(let faulty, let bytes) where faulty == step:
            send(bytes, on: connection)
        case .rewrite(let faulty, let change) where faulty == step:
            send(Self.response("200 OK", change(body)), on: connection)
        case .status(let faulty, let status) where faulty == step:
            send(Self.response(status, body), on: connection)
        default:
            send(Self.response("200 OK", body), on: connection)
        }
    }

    private func send(_ bytes: Data, on connection: NWConnection) {
        connection.send(content: bytes, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func record(_ event: Event) {
        events.append(event)
        waiters.removeAll { waiter in
            guard waiter.event == event else { return false }
            waiter.continuation.resume()
            return true
        }
    }

    // MARK: Pairing

    private var client: Client? {
        switch state {
        case .idle: nil
        case .waiting(let client, _, _), .certificate(let client, _), .challenge(let client, _, _, _),
             .proof(let client, _, _), .confirm(let client): client
        }
    }

    /// Records a client certificate that reached the TLS listener, and says
    /// whether the host accepts it.
    private func receive(_ leaf: Data) -> Bool {
        offered.append(leaf)
        return permitsTLS(leaf)
    }

    /// As the host's `permitsTLS`: the device confirming a pairing, and the
    /// devices it trusts.
    private func permitsTLS(_ leaf: Data) -> Bool {
        if case .confirm(let client) = state, client.der == leaf { return true }
        return trusted.contains(leaf)
    }

    private func hold(_ query: [String: String], on connection: NWConnection, ended: Bool) {
        guard case .idle = state, let id = query["uniqueid"], (1...128).contains(id.utf8.count),
              id.utf8.allSatisfy({ (33...126).contains($0) }), query["clientchallenge"] == nil,
              query["serverchallengeresp"] == nil, query["clientpairingsecret"] == nil,
              let salt = query["salt"].flatMap(Self.bytes), salt.count == 16,
              let pem = query["clientcert"], (1...16_384).contains(pem.utf8.count),
              let client = Self.bytes(pem).flatMap({ Self.client(pem: $0, id: id) }) else {
            return reply(nil, Self.paired(false), on: connection)
        }
        guard !ended else { return connection.cancel() }
        state = .waiting(client, salt: salt, connection: connection)
        // One request per connection: anything more, or its end, withdraws it.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
            guard let self, case .waiting(_, _, let held) = state, held === connection else { return }
            state = .idle
            connection.cancel()
            record(.withdrawn)
        }
        record(.held)
    }

    private func advance(_ query: [String: String], peer: Data?) -> (Step?, String) {
        let commands = ["phrase", "clientchallenge", "serverchallengeresp", "clientpairingsecret"]
        let step: Step? = query["clientchallenge"] != nil ? .challenge : query["serverchallengeresp"] != nil
            ? .secret : query["clientpairingsecret"] != nil ? .proof : query["phrase"] == "pairchallenge" ? .confirm : nil
        guard commands.filter({ query[$0] != nil }).count == 1, let id = query["uniqueid"], id == client?.id,
              (peer == nil) == (step != .confirm) else {
            state = .idle
            return (step, Self.paired(false))
        }
        switch state {
        case .certificate(let client, let key):
            guard let request = query["clientchallenge"].flatMap(Self.bytes), request.count == 16 else { break }
            let clientChallenge = Self.aes(request, key: key, CCOperation(kCCDecrypt))
            let challenge = Self.random(), secret = chosenSecret ?? Self.random()
            let digest = Data(SHA256.hash(data: clientChallenge + Self.signatureValue(certificate) + secret))
            state = .challenge(client, key: key, challenge: challenge, secret: secret)
            let reply = Self.aes(digest + challenge, key: key, CCOperation(kCCEncrypt))
            return (step, Self.paired(true, "<challengeresponse>\(Self.hex(reply))</challengeresponse>"))
        case .challenge(let client, let key, let challenge, let secret):
            guard let request = query["serverchallengeresp"].flatMap(Self.bytes), request.count == 32 else { break }
            let digest = Self.aes(request, key: key, CCOperation(kCCDecrypt))
            var signed = SecKeyCreateSignature(secretKey, .rsaSignatureMessagePKCS1v15SHA256, secret as CFData, nil)! as Data
            if case .signatureWithoutLeadingZero = fault { signed = signed.dropFirst() }
            state = .proof(client, challenge: challenge, digest: digest)
            return (step, Self.paired(true, "<pairingsecret>\(Self.hex(secret + signed))</pairingsecret>"))
        case .proof(let client, let challenge, let digest):
            guard let request = query["clientpairingsecret"].flatMap(Self.bytes),
                  request.count == 16 + SecKeyGetBlockSize(client.key) else { break }
            let secret = request.prefix(16)
            guard SecKeyVerifySignature(client.key, .rsaSignatureMessagePKCS1v15SHA256, secret as CFData,
                                        request.dropFirst(16) as CFData, nil),
                  Data(SHA256.hash(data: challenge + client.signature + secret)) == digest else { break }
            state = .confirm(client)
            return (step, Self.paired(true))
        case .confirm(let client):
            guard peer == client.der, query["phrase"] == "pairchallenge" else { break }
            state = .idle
            trusted.insert(client.der)
            record(.trusted(client.der))
            return (step, Self.paired(true))
        case .idle, .waiting:
            break
        }
        state = .idle
        return (step, Self.paired(false))
    }

    // MARK: Formats and arithmetic, independent of the kit

    private static func paired(_ paired: Bool, _ fields: String = "") -> String {
        "<root status_code=\"200\"><paired>\(paired ? 1 : 0)</paired>\(fields)</root>"
    }

    static func response(_ status: String, _ body: String) -> Data {
        Data(("HTTP/1.1 \(status)\r\nContent-Type: application/xml; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            + body).utf8)
    }

    private static func client(pem: Data, id: String) -> Client? {
        let lines = String(decoding: pem, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard lines.count >= 3, lines.first == "-----BEGIN CERTIFICATE-----",
              lines.last == "-----END CERTIFICATE-----",
              let der = Data(base64Encoded: lines.dropFirst().dropLast().joined()),
              let certificate = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecCertificateCopyKey(certificate), [256, 384, 512].contains(SecKeyGetBlockSize(key)),
              SecKeyIsAlgorithmSupported(key, .verify, .rsaSignatureMessagePKCS1v15SHA256) else { return nil }
        return Client(id: id, der: der, key: key, signature: signatureValue(der, keySize: SecKeyGetBlockSize(key)))
    }

    /// A random secret whose signature by `key` starts with a zero byte. One
    /// signature in 256 does, so this takes a fraction of a second.
    private static func secret(whoseSignatureStartsWithZero key: SecKey) -> Data {
        while true {
            let secret = random()
            let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, secret as CFData, nil)!
            if (signature as Data).first == 0 { return secret }
        }
    }

    /// A self-signed RSA certificate ends with its signature, as long as its key.
    private static func signatureValue(_ der: Data, keySize: Int = 256) -> Data { Data(der.suffix(keySize)) }

    static func pem(_ der: Data) -> String {
        let body = der.base64EncodedString()
        let lines = stride(from: 0, to: body.count, by: 64).map { offset in
            let start = body.index(body.startIndex, offsetBy: offset)
            return String(body[start..<(body.index(start, offsetBy: 64, limitedBy: body.endIndex) ?? body.endIndex)])
        }
        return (["-----BEGIN CERTIFICATE-----"] + lines + ["-----END CERTIFICATE-----"]).joined(separator: "\n") + "\n"
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    private static func bytes(_ hex: String) -> Data? {
        guard hex.utf8.count.isMultiple(of: 2), hex.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    private static func random() -> Data { Data((0..<16).map { _ in UInt8.random(in: 0...255) }) }

    private static func aes(_ input: Data, key: Data, _ operation: CCOperation) -> Data {
        var output = [UInt8](repeating: 0, count: input.count)
        var written = 0
        let status = key.withUnsafeBytes { rawKey in
            input.withUnsafeBytes { rawInput in
                CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode), rawKey.baseAddress,
                        rawKey.count, nil, rawInput.baseAddress, rawInput.count, &output, output.count, &written)
            }
        }
        precondition(status == kCCSuccess && written == input.count)
        return Data(output)
    }

    private static func peerCertificate(_ connection: NWConnection) -> Data? {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
        else { return nil }
        var leaf: Data?
        _ = sec_protocol_metadata_access_peer_certificate_chain(metadata.securityProtocolMetadata) {
            if leaf == nil { leaf = SecCertificateCopyData(sec_certificate_copy_ref($0).takeRetainedValue()) as Data }
        }
        return leaf
    }
}

private final class Verifier: @unchecked Sendable {
    // Set once, before either listener starts.
    weak var host: SyntheticHost?
}

/// One bodyless GET, refused for anything the host's request reader refuses.
private struct Request {
    let path: String
    let query: [String: String]
    let host: String?

    init?(_ head: Data) {
        guard head.allSatisfy({ (32...126).contains($0) || $0 == 13 || $0 == 10 }) else { return nil }
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        guard lines.count <= 65, lines.allSatisfy({ $0.utf8.allSatisfy { (32...126).contains($0) } }) else { return nil }
        let start = lines[0].components(separatedBy: " ")
        guard start.count == 3, start[0] == "GET", ["HTTP/1.1", "HTTP/1.0"].contains(start[2]) else { return nil }
        var names = Set<String>()
        var host: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
                  names.insert(name).inserted else { return nil }
            switch name {
            case "host" where value.isEmpty || value.contains(" "): return nil
            case "host": host = value
            case "content-length" where value != "0": return nil
            case "transfer-encoding", "upgrade", "expect", "content-encoding": return nil
            default: break
            }
        }
        guard start[2] == "HTTP/1.0" || names.contains("host") else { return nil }
        let target = start[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = target.first, path.hasPrefix("/"), path.count > 1,
              path.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              !start[1].contains("#") else { return nil }
        var query: [String: String] = [:]
        if target.count == 2 {
            for item in target[1].split(separator: "&", omittingEmptySubsequences: false) {
                let fields = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard fields.count == 2, query.count < 64, let name = fields[0].removingPercentEncoding,
                      !name.isEmpty, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
                      let value = fields[1].removingPercentEncoding,
                      value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                      query.updateValue(value, forKey: name) == nil else { return nil }
            }
        }
        self.path = String(path)
        self.query = query
        self.host = host
    }
}
