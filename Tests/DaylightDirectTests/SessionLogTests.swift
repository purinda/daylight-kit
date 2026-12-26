#if DAYLIGHT_SESSION_DIAGNOSTICS
@testable import DaylightDirect
import Foundation
import Testing

struct SessionLogTests {
    private func withFile(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root.appending(path: "events.json"))
    }

    @Test func keepsTheLastSixteenEndingsInOrder() throws {
        try withFile { file in
            for number in 1...21 { try SessionLog.append(number, to: file) }
            let events = try JSONDecoder().decode([Int].self, from: Data(contentsOf: file))
            #expect(events == Array(6...21))
        }
    }

    @Test func startsFreshAfterCorruptOrOversizedData() throws {
        try withFile { file in
            for prefix in ["[1,", "[1]" + String(repeating: " ", count: 65_536)] {
                try Data(prefix.utf8).write(to: file)
                try SessionLog.append(2, to: file)
                #expect(try JSONDecoder().decode([Int].self, from: Data(contentsOf: file)) == [2])
            }
        }
    }

    @Test func keepsNewestEventEvenIfHistoryHitsTheByteLimit() throws {
        try withFile { file in
            let older = String(repeating: "a", count: 40_000)
            let newer = String(repeating: "b", count: 30_000)
            try SessionLog.append(older, to: file, limit: 192)
            try SessionLog.append(newer, to: file, limit: 192)
            let events = try JSONDecoder().decode([String].self, from: Data(contentsOf: file))
            #expect(events == [newer])
        }
    }

    @Test func readsEntriesWrittenBeforeAttemptIDs() throws {
        let data = Data(#"[{"endedAt":"2026-12-26T04:14:42Z","durationMs":119595,"reason":"disconnected","origin":"clientStop","controlSilenceMs":1322}]"#.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entries = try decoder.decode([SessionDiagnosticEvent].self, from: data)
        #expect(entries.first?.origin == .clientStop)
        #expect(entries.first?.attemptID == nil)
    }

    @Test func unavailableCacheDirectoryIsHarmless() throws {
        try SessionLog.append(1, to: nil)
    }
}
#endif
