#if DAYLIGHT_SESSION_DIAGNOSTICS && (os(macOS) || targetEnvironment(simulator))
import DaylightWire
import Foundation
import Testing
@testable import DaylightDirect
@testable import DaylightMedia

@Suite struct RecoveryFragmentTraceTests {
    @Test func requiresBothBenchmarkFlags() {
        #expect(RecoveryFragmentTrace.make(environment: ["DAYLIGHT_BENCHMARK": "1"]) == nil)
        #expect(RecoveryFragmentTrace.make(environment: ["DAYLIGHT_BENCHMARK_CLIENT_TRACE": "1"]) == nil)
        #expect(RecoveryFragmentTrace.make(environment: ["DAYLIGHT_BENCHMARK": "1",
                                                         "DAYLIGHT_BENCHMARK_CLIENT_TRACE": "1"]) != nil)
        #expect(MediaDiagnostics(traceKeyframes: true).summary(at: .now).recoveryPictures == nil)
    }

    @Test func parityOnlyThenRepairAndTrailingPackets() throws {
        let trace = RecoveryFragmentTrace()
        var stream = PictureStream(codec: .h264)
        stream.fragmentTrace = trace
        var video = SyntheticVideo(number: 30)
        let bytes = SyntheticVideo.picture(3000, isKeyframe: true)
        let packets = video.packets(of: bytes, isKeyframe: true)[0]
        _ = try stream.receive(packets[4])
        let partial = try #require(trace.summary(at: .now).pictures.first)
        #expect(partial.picture == 30 && partial.blocks == 1 && partial.seenBlocks == 1)
        #expect(partial.required == 3 && partial.data == 0 && partial.parity == 1 && partial.shortfall == 2)

        _ = try stream.receive(packets[4])
        _ = try stream.receive(packets[2])
        #expect(trace.summary(at: .now).pictures.first?.shortfall == 1)
        let ready = try stream.receive(packets[1])
        #expect(ready.first?.bytes == bytes && stream.rebuiltPackets == 1)
        _ = try stream.receive(packets[3])
        let complete = try #require(trace.summary(at: .now).pictures.first)
        #expect(complete.assembled && complete.shortfall == 0 && complete.duplicate == 1)
        #expect(complete.data == 2 && complete.parity == 2 && complete.late == 0)
    }

    @Test func latePacketDoesNotFillGapAndReorderedDeltaDisappears() throws {
        let trace = RecoveryFragmentTrace()
        var stream = PictureStream(codec: .h264)
        stream.fragmentTrace = trace
        var video = SyntheticVideo(number: 30)
        let key = video.packets(of: SyntheticVideo.picture(3000, isKeyframe: true), isKeyframe: true)[0]
        _ = try stream.receive(key[0])
        video.number = 33
        let delta = video.packets(of: SyntheticVideo.picture(3000, isKeyframe: false), isKeyframe: false)[0]
        for packet in [delta[1], delta[0], delta[2], delta[3], key[1]] { _ = try stream.receive(packet) }
        let pictures = trace.summary(at: .now).pictures
        #expect(pictures.count == 1)
        let partial = try #require(pictures.first)
        #expect(partial.picture == 30 && partial.data == 2 && partial.late == 1)
        #expect(!partial.assembled && partial.shortfall == 2)
    }

    @Test func assemblyFailureResetsAdmittedCount() throws {
        let trace = RecoveryFragmentTrace()
        var stream = PictureStream(codec: .h264)
        stream.fragmentTrace = trace
        var video = SyntheticVideo()
        let packets = video.packets(of: SyntheticVideo.picture(3000, isKeyframe: true), isKeyframe: true)[0]
        _ = try stream.receive(packets[0])
        var mismatched = packets[1]
        mismatched[4] ^= 1
        #expect(throws: WireError.malformed) { try stream.receive(mismatched) }
        let partial = try #require(trace.summary(at: .now).pictures.first)
        #expect(partial.rejected == 1 && partial.shortfall == 3 && !partial.assembled)
    }

    @Test func boundedSummaryIncludesAgesAndSignalsTruncation() throws {
        let trace = RecoveryFragmentTrace()
        let diagnostics = MediaDiagnostics(traceKeyframes: true, recoveryTrace: trace)
        var video = SyntheticVideo()
        var packet = video.packets(of: SyntheticVideo.picture(3000, isKeyframe: true), isKeyframe: true)[0][2]
        let start = ContinuousClock.now
        for id in 1...65 {
            packet[20] = UInt8(id)
            trace.observe(try VideoPacket(packet), .accepted, at: start + .milliseconds(id))
        }
        let summary = diagnostics.summary(at: start + .milliseconds(100))
        #expect(summary.recoveryTruncated == true && summary.recoveryPictures?.count == 64)
        #expect(summary.recoveryPictures?.first?.firstAgeMs == 99)
        #expect(summary.recoveryPictures?.last?.lastAgeMs == 36)
        let bytes = try JSONEncoder().encode(summary)
        #expect(bytes.count < 16 * 1024)
        #expect(try JSONDecoder().decode(MediaDiagnostics.Summary.self, from: bytes) == summary)
    }
}
#endif
