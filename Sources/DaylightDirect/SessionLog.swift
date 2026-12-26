#if DAYLIGHT_SESSION_DIAGNOSTICS
import Foundation
import os

/// Only the diagnostic iOS build persists session endings. The app's
/// caches are local, purgeable and excluded from device backups.
enum SessionLog {
    private static let queue = DispatchQueue(label: "app.daylight.kit.session-log", qos: .utility)
    private static let byteLimit = 64 * 1024

    static func record(_ event: SessionDiagnosticEvent) {
        #if os(iOS)
        queue.async {
            let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            do {
                try append(event, to: directory?.appending(path: "Daylight-session-diagnostics.json"))
            } catch {
                Logger(subsystem: "app.daylight.kit", category: "session").error("Could not save session diagnostics.")
            }
        }
        #endif
    }

    /// Only the log queue writes this file. Discard malformed or obsolete
    /// cache contents, but leave an inaccessible file alone.
    static func append<Event: Codable>(_ event: Event, to file: URL?) throws {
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
        let bytes = try encoder.encode(Array(events.suffix(15)) + [event])
        guard bytes.count <= byteLimit else { return }
        try bytes.write(to: file, options: .atomic)
    }
}
#endif
