import CryptoKit
import DaylightIdentity
import Foundation
import Network
import Security

/// The QUIC side of a Daylight host on 127.0.0.1, written from the host's
/// `DirectTransport`. It shares no code with the client it tests, and a test
/// can make it go wrong in one chosen way. Like the host, it takes one
/// device, by its certificate, and drops any connection that fails.
final class SyntheticLinkHost: @unchecked Sendable {
    enum Fault: Sendable {
        /// Closes this many connections once they are proven, then behaves.
        case closes(Int)
        /// Never asks the device for its certificate.
        case asksNoCertificate
        /// Greets the device with these bytes.
        case greets(Data)
        /// Never greets the device.
        case neverGreets
        /// Takes datagrams of no more than this many bytes, 0 for none.
        case datagrams(Int)
        /// Speaks another protocol.
        case protocolName(String)
    }

    /// One message from a device, by its kind and payload alone.
    struct Message: Equatable, Sendable {
        let kind: UInt8
        let payload: Data
    }

    /// One device's connection, once it has greeted the host.
    final class Peer: @unchecked Sendable {
        let control: NWConnection
        let datagrams: NWConnection
        fileprivate let group: NWConnectionGroup

        fileprivate init(_ group: NWConnectionGroup, _ control: NWConnection, _ datagrams: NWConnection) {
            self.group = group
            self.control = control
            self.datagrams = datagrams
        }

        func send(_ bytes: Data) {
            control.send(content: bytes, completion: .idempotent)
        }

        /// Sends `bytes` and the end of the stream together. The connection
        /// stays open, and so does the device's side of the stream.
        func finish(_ bytes: Data) {
            control.send(content: bytes, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        }

        /// Sends one message of `kind`, framed here without the kit's code.
        func send(_ kind: UInt8, _ payload: Data) {
            send(Data([kind, UInt8(payload.count >> 16 & 0xFF), UInt8(payload.count >> 8 & 0xFF),
                       UInt8(payload.count & 0xFF)]) + payload)
        }

        /// The device's next message that is not a ping, or nil once the
        /// stream has ended. Answers each ping first if `answering`.
        func next(answering: Bool = true) async -> Message? {
            while let message = await nextOfAny() {
                guard message.kind == 0x30 else { return message }
                if answering { send(0x31, message.payload) }
            }
            return nil
        }

        /// The device's next message, or nil once the stream has ended.
        func nextOfAny() async -> Message? {
            guard let header = await read(4) else { return nil }
            let length = header.dropFirst().reduce(0) { $0 << 8 | Int($1) }
            guard let payload = await read(length) else { return nil }
            return Message(kind: header[0], payload: payload)
        }

        /// Closes the stream if the test's time runs out, so that a test
        /// fails then and never waits for good.
        private func read(_ count: Int) async -> Data? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    control.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                        continuation.resume(returning: data?.count == count ? data : nil)
                    }
                }
            } onCancel: {
                control.forceCancel()
            }
        }

        func close() {
            control.forceCancel()
            datagrams.forceCancel()
            group.cancel()
        }
    }

    let queue = DispatchQueue(label: "SyntheticLinkHost")
    private(set) var port: UInt16 = 0
    /// Each device that the host greeted, and each spare stream one opened.
    let peers: AsyncStream<Peer>
    let streams: AsyncStream<NWConnection>
    /// Each device that greeted the host.
    let hellos: AsyncStream<Void>
    private let helloed: AsyncStream<Void>.Continuation
    private let greeted: AsyncStream<Peer>.Continuation
    private let opened: AsyncStream<NWConnection>.Continuation
    private let fault: Fault?
    private let device: Data
    private let checkFingerprint: Bool
    private let listener: NWListener
    // Everything below belongs to `queue`.
    private var groups: [NWConnectionGroup] = []
    private var kept: [NWConnection] = []
    private var arrivals = 0
    private var presented: [Data] = []
    private var identifiers: [UInt64] = []

    init(_ identity: DeviceIdentity, for device: Data, fault: Fault? = nil,
         listeningOn port: NWEndpoint.Port = .any, checkFingerprint: Bool = false) async throws {
        self.checkFingerprint = checkFingerprint
        self.fault = fault
        self.device = device
        (peers, greeted) = AsyncStream.makeStream()
        (streams, opened) = AsyncStream.makeStream()
        (hellos, helloed) = AsyncStream.makeStream()
        let checker = Checker()
        listener = try NWListener(using: Self.parameters(sec_identity_create(identity.tlsIdentity())!, fault, checker,
                                                         queue, port))
        checker.host = self
        listener.newConnectionGroupHandler = { [weak self] group in self?.accept(group) }
        self.port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error), .waiting(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// Closes every connection. A test that lets go of the host without this
    /// may lose it, and them, before it is done.
    func stop() {
        listener.cancel()
        queue.async { [groups, kept] in
            kept.forEach { $0.forceCancel() }
            groups.forEach { $0.cancel() }
        }
        greeted.finish()
        opened.finish()
        helloed.finish()
    }

    var endpoint: NWEndpoint { .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!) }

    /// How many connections arrived.
    var connections: Int { queue.sync { arrivals } }
    /// Every certificate that a device presented, whether or not it was the
    /// one this host takes.
    var certificates: [Data] { queue.sync { presented } }
    /// The number of each stream that a device opened and used, in order.
    var streamNumbers: [UInt64] { queue.sync { identifiers } }

    /// The checker is made before the host it asks.
    private final class Checker: @unchecked Sendable { weak var host: SyntheticLinkHost? }

    private static func parameters(_ identity: sec_identity_t, _ fault: Fault?, _ checker: Checker,
                                   _ queue: DispatchQueue, _ port: NWEndpoint.Port) -> NWParameters {
        var name = "daylight-direct/1", datagram = 1200, asks = true
        switch fault {
        case .protocolName(let other): name = other
        case .datagrams(let size): datagram = size
        case .asksNoCertificate: asks = false
        default: break
        }
        let quic = NWProtocolQUIC.Options(alpn: [name])
        quic.direction = .bidirectional
        quic.initialMaxStreamsBidirectional = 3
        quic.initialMaxStreamsUnidirectional = 0
        quic.maxDatagramFrameSize = datagram
        let tls = quic.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(tls, .TLSv13)
        sec_protocol_options_set_tls_resumption_enabled(tls, false)
        sec_protocol_options_set_tls_tickets_enabled(tls, false)
        sec_protocol_options_set_local_identity(tls, identity)
        if asks {
            sec_protocol_options_set_peer_authentication_required(tls, true)
            sec_protocol_options_set_verify_block(tls, { _, trust, complete in
                let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue())
                let leaf = (chain as? [SecCertificate])?.first.map { SecCertificateCopyData($0) as Data }
                complete(leaf.map { checker.host?.takes($0) ?? false } ?? false)
            }, queue)
        }
        let parameters = NWParameters(quic: quic)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        return parameters
    }

    private func takes(_ certificate: Data) -> Bool {
        presented.append(certificate)
        return checkFingerprint ? Data(SHA256.hash(data: certificate)) == device : certificate == device
    }

    private func accept(_ group: NWConnectionGroup) {
        arrivals += 1
        groups.append(group)
        group.newConnectionHandler = { [weak self, weak group] stream in
            guard let self, let group else { return }
            kept.append(stream)
            stream.stateUpdateHandler = { [weak self, weak stream] state in
                guard case .ready = state, let self, let stream else { return }
                stream.stateUpdateHandler = nil
                let quic = stream.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata
                let number = quic?.streamIdentifier ?? .max
                identifiers.append(number)
                switch number {
                case 4: greet(stream, of: group)
                case 8: opened.yield(stream)
                default: break
                }
            }
            stream.start(queue: queue)
        }
        group.stateUpdateHandler = { _ in }
        group.start(queue: queue)
    }

    private func greet(_ control: NWConnection, of group: NWConnectionGroup) {
        control.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, _, _ in
            guard let self, data == Data("DLDC1".utf8) else { return }
            var greeting = Data("DLDH1".utf8)
            helloed.yield()
            switch fault {
            case .closes(let count) where arrivals <= count:
                control.forceCancel()
                return group.cancel()
            case .greets(let other): greeting = other
            case .neverGreets: return
            default: break
            }
            let options = NWProtocolQUIC.Options()
            options.isDatagram = true
            guard let datagrams = group.extract(using: options) else { return }
            kept.append(datagrams)
            datagrams.start(queue: queue)
            let peer = Peer(group, control, datagrams)
            peer.send(greeting)
            greeted.yield(peer)
        }
    }
}
