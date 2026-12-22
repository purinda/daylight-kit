import CoreVideo
import Foundation
import os
@testable import DaylightMedia

/// What happened to the pictures a test gave, in the order it happened.
final class DecodingLog: Sendable {
    enum Event: Equatable, Sendable {
        /// The decoder was given the picture.
        case asked(UInt32)
        case shown(UInt32)
        /// Decoding stopped at the picture.
        case halted(UInt32)
        case reset
    }

    private let events = OSAllocatedUnfairLock(initialState: [Event]())
    private let added: AsyncStream<Event>
    private let adding: AsyncStream<Event>.Continuation

    init() { (added, adding) = AsyncStream.makeStream() }

    func add(_ event: Event) {
        events.withLock { $0.append(event) }
        adding.yield(event)
    }

    /// Returns once `event` has happened, having passed over those before
    /// it. Ask for events in the order they happen.
    func wait(for event: Event) async {
        for await next in added where next == event { return }
    }

    var all: [Event] { events.withLock(\.self) }
    var asked: [UInt32] { all.compactMap { if case .asked(let number) = $0 { number } else { nil } } }
    var shown: [UInt32] { all.compactMap { if case .shown(let number) = $0 { number } else { nil } } }
    var halted: [UInt32] { all.compactMap { if case .halted(let number) = $0 { number } else { nil } } }
    var resets: Int { all.count { $0 == .reset } }
}

/// Stands in for the system's decoder. It answers at once, or keeps each
/// picture until a test tells it to answer, and can't decode the pictures
/// that a test names.
final class SyntheticDecoder: PictureDecoder, @unchecked Sendable {
    private struct Held: Sendable {
        let picture: EncodedPicture
        let done: @Sendable (DecodedPicture?) -> Void
    }

    /// Any pixels: nothing looks at them.
    nonisolated(unsafe) static let pixels: CVPixelBuffer = {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &pixels)
        return pixels!
    }()

    private let log: DecodingLog
    private let holds: Bool
    private let refuses: Set<UInt32>
    private let held = OSAllocatedUnfairLock(initialState: [Held]())
    private let given = OSAllocatedUnfairLock(initialState: [EncodedPicture]())

    init(_ log: DecodingLog, holds: Bool = false, refuses: Set<UInt32> = []) {
        self.log = log
        self.holds = holds
        self.refuses = refuses
    }

    /// Every picture it has been given.
    var pictures: [EncodedPicture] { given.withLock(\.self) }

    func decode(_ picture: EncodedPicture, done: @escaping @Sendable (DecodedPicture?) -> Void) {
        given.withLock { $0.append(picture) }
        log.add(.asked(picture.number))
        let held = Held(picture: picture, done: done)
        if holds { self.held.withLock { $0.append(held) } } else { answer(held) }
    }

    func reset() { log.add(.reset) }

    /// Answers for the oldest picture it keeps, or for the one numbered
    /// `number`.
    func answer(_ number: UInt32? = nil) {
        let next = held.withLock { held -> Held? in
            guard let index = number.map({ number in held.firstIndex { $0.picture.number == number } }) ?? held.indices.first
            else { return nil }
            return held.remove(at: index)
        }
        precondition(next != nil, "The decoder keeps no such picture")
        answer(next!)
    }

    func answer(count: Int) {
        for _ in 0..<count { answer() }
    }

    private func answer(_ held: Held) {
        let picture = held.picture
        held.done(refuses.contains(picture.number)
            ? nil : DecodedPicture(pixels: Self.pixels, number: picture.number, ticks: picture.ticks))
    }
}
