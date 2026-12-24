import Foundation
import os
import Testing
@testable import DaylightSharing

struct ShareStreamTests {
    private final class Bytes: ShareStream {
        let data = OSAllocatedUnfairLock(initialState: Data())

        func read(_ count: Int, then: @escaping @Sendable (Data?) -> Void) {
            then(data.withLock { buffer -> Data? in
                guard buffer.count >= count else { return nil }
                defer { buffer.removeFirst(count) }
                return buffer.prefix(count)
            })
        }

        func write(_ bytes: Data, then: @escaping @Sendable (Bool) -> Void) {
            data.withLock { $0.append(bytes) }
            then(true)
        }

        func close() {}
    }

    @Test func framesShareOneOrderedStream() {
        let stream = Bytes()
        stream.send(Data([1, 5])) { ok in #expect(ok) }
        #expect(stream.data.withLock { $0 } == Data([0, 0, 0, 2, 1, 5]))
        let text = ShareFrame(1, .text("Hello")).wire
        stream.send(text) { ok in #expect(ok) }
        stream.receive { body in #expect(body == Data([1, 5])) }
        stream.receive { body in #expect(body == text) }
        stream.receive { body in #expect(body == nil) }
    }

    @Test func refusesAnOversizedBodyWithoutReadingIt() {
        let stream = Bytes()
        stream.write(Data([255, 255, 255, 255, 1, 5])) { ok in #expect(ok) }
        stream.receive { body in #expect(body == nil) }
        #expect(stream.data.withLock { $0 } == Data([1, 5]))
    }
}
