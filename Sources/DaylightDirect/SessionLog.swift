#if DAYLIGHT_SESSION_DIAGNOSTICS
import Foundation
import os

/// Only the diagnostic iOS build persists session endings. The app's
/// caches are local, purgeable and excluded from device backups.
public enum SessionLog {
    /// The app scopes this to a single attempt, including any child tasks
    /// that dial it. The identifier never goes on the wire.
    @TaskLocal public static var attemptID: UUID?

    private static let queue = DispatchQueue(label: "app.daylight.kit.session-log", qos: .utility)
    private static let byteLimit = 64 * 1024

    static func record(_ event: SessionDiagnosticEvent) {
        enqueue(event, name: "Daylight-session-diagnostics.json", limit: 16)
    }

    /// The app owns its event schema. Keep its alert and lifecycle history
    /// separate so an alert after teardown can still be matched to the session.
    public static func recordAppEvent<Event: Codable & Sendable>(_ event: Event) {
        enqueue(event, name: "Daylight-connection-events.json", limit: 192)
    }

    private static func enqueue<Event: Codable & Sendable>(_ event: Event, name: String, limit: Int) {
        #if os(iOS)
        queue.async {
            let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            do {
                try append(event, to: directory?.appending(path: name), limit: limit)
            } catch {
                Logger(subsystem: "app.daylight.kit", category: "session").error("Could not save session diagnostics.")
            }
        }
        #endif
    }

    /// Only the log queue writes this file. Discard malformed or obsolete
    /// cache contents, but leave an inaccessible file alone.
    static func append<Event: Codable>(_ event: Event, to file: URL?, limit: Int = 16) throws {
        guard let file else { return }
        var events = [Event]()
        do {
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            if let bytes = try input.read(upToCount: byteLimit + 1), bytes.count <= byteLimit {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                events = (try? decoder.decode([Event].self, from: bytes)) ?? []
            }
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            // First session, or the system cleared the cache.
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        events = Array(events.suffix(limit - 1)) + [event]
        var bytes = try encoder.encode(events)
        // A long trail should evict old entries, never silence the recorder.
        while bytes.count > byteLimit, events.count > 1 {
            events.removeFirst()
            bytes = try encoder.encode(events)
        }
        #if targetEnvironment(simulator) || os(macOS)
        // A benchmark with several full traces must still save the ending.
        // Trim the oldest second of transfer reports at a time, off the control queue.
        if bytes.count > byteLimit, var session = event as? SessionDiagnosticEvent {
            while bytes.count > byteLimit, let count = session.clientQUIC?.count, count > 0 {
                session.clientQUIC?.removeFirst(min(count, 4))
                session.clientQUICTruncated = true
                bytes = try encoder.encode([session])
            }
        }
        #endif
        guard bytes.count <= byteLimit else { return }
        try bytes.write(to: file, options: .atomic)
    }
}
#endif
