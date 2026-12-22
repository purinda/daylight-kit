@testable import DaylightDirect
import DaylightIdentity
import Foundation
import Testing

/// Bytes recorded once from the Daylight host, with keys made for the
/// recording and then discarded. The host tests itself against the same
/// file, so a change on either side that stops reading it fails there.
struct HostRecordingTests {
    private struct Recording: Decodable {
        let hostCertificate, deviceCertificate, request, answer, launched: Data
    }

    private static let hostID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    private let recorded: Recording
    private let device: PeerVerifier

    init() throws {
        let url = try #require(Bundle.module.url(forResource: "direct-v1", withExtension: "json",
                                                 subdirectory: "Fixtures"))
        recorded = try JSONDecoder().decode(Recording.self, from: Data(contentsOf: url))
        device = try PeerVerifier(localCertificate: recorded.deviceCertificate,
                                  peerCertificate: recorded.hostCertificate, role: .client)
    }

    @Test func readsTheRequestTheHostAccepted() throws {
        let request = try WakeRequest(wire: recorded.request)
        #expect(request.host == Self.hostID)
        #expect(request.issuedMilliseconds == 1_800_000_000_123)
        // The pair and the signature follow from the two certificates.
        #expect(request.pairID == device.pairID)
        let host = try PeerVerifier(localCertificate: recorded.hostCertificate,
                                    peerCertificate: recorded.deviceCertificate, role: .host)
        try request.verify(host: Self.hostID, now: Date(timeIntervalSince1970: 1_800_000_030), verifier: host)
    }

    @Test func readsTheHostsAnswer() throws {
        let request = try WakeRequest(wire: recorded.request)
        #expect(try WakeAnswer(wire: recorded.answer, to: request, verifier: device).port == 50_000)
        // Changed anywhere, it is no longer the host's.
        for index in recorded.answer.indices {
            var changed = recorded.answer
            changed[index] ^= 0x01
            #expect(throws: WakeAnswer.Failure.self) { try WakeAnswer(wire: changed, to: request, verifier: device) }
        }
    }

    @Test func readsTheDesktopTheHostDescribes() throws {
        #expect(recorded.launched.count == 22)
        let header = try HostMessage.Header(recorded.launched.prefix(4))
        let message = try HostMessage(header, payload: recorded.launched.dropFirst(4))
        guard case .launched(let reply) = message else {
            Issue.record("read as \(message)")
            return
        }
        #expect(reply.width == 2560 && reply.height == 1440 && reply.frameRate == 60)
        #expect(reply.codec == .hevc && reply.audio && reply.inputAllowed)
        #expect(reply.startBitrate == 40_000 && reply.maximumBitrate == 60_000)
        #expect(reply.sharing == [.sendText, .receiveFiles])
    }
}
