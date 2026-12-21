import DaylightInput
import Foundation
import Testing

/// Messages that move the Mac's pointer.
struct PointerTests {
    /// Runs `body`, keeping its typed error.
    private func outcome(_ body: () throws(InputMessageError) -> InputMessage) -> Result<Data, InputMessageError> {
        do throws(InputMessageError) { return .success(try body().bytes) } catch { return .failure(error) }
    }

    @Test func matchesTheHostsOwnPositions() throws {
        #expect(try InputMessage.pointerPosition(x: 3839, y: 2159, width: 3840, height: 2160).bytes
                == Data(HostVectors.position))
        var origin = HostVectors.position
        origin.replaceSubrange(8..<12, with: [0, 0, 0, 0])
        #expect(try InputMessage.pointerPosition(x: 0, y: 0, width: 3840, height: 2160).bytes == Data(origin))
    }

    @Test func matchesTheHostsOwnMovement() throws {
        #expect(try InputMessage.pointerMovement(dx: .min, dy: .max).bytes == Data(HostVectors.movement))
    }

    @Test func sendsTheLastPositionOnEachSide() throws {
        // A 2 by 32768 area: the smallest side and the largest.
        let message = try InputMessage.pointerPosition(x: 1, y: 32767, width: 2, height: 32768)
        #expect(message.bytes == Data([0, 0, 0, 14, 5, 0, 0, 0, 0, 1, 0x7f, 0xff, 0, 0, 0, 1, 0x7f, 0xff]))
    }

    @Test(arguments: [
        (-1, 0, 100, 100), (100, 0, 100, 100), (0, -1, 100, 100), (0, 100, 100, 100),
        (0, 0, 1, 100), (0, 0, 100, 1), (0, 0, 32769, 100), (0, 0, 100, 32769), (0, 0, 0, 0),
    ])
    func refusesAPositionOutsideItsArea(_ x: Int, _ y: Int, _ width: Int, _ height: Int) {
        #expect(outcome { () throws(InputMessageError) in
            try InputMessage.pointerPosition(x: x, y: y, width: width, height: height)
        } == .failure(.outOfRange))
    }

    @Test func refusesAMovementOfZero() {
        #expect(outcome { () throws(InputMessageError) in try InputMessage.pointerMovement(dx: 0, dy: 0) }
                == .failure(.zero))
    }

    @Test func makesOnlyPositionsTheHostAccepts() throws {
        for (width, height) in [(2, 2), (3840, 2160), (2, 32768), (32768, 2), (32768, 32768), (1179, 2556)] {
            let positions = [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1), (width / 2, height / 3)]
            for (x, y) in positions {
                let message = try InputMessage.pointerPosition(x: x, y: y, width: width, height: height)
                #expect(HostRules.accept(message.bytes), "(\(x), \(y)) in \(width) by \(height)")
            }
        }
    }

    @Test func makesOnlyMovementsTheHostAccepts() throws {
        for (dx, dy): (Int16, Int16) in [(1, 0), (0, -1), (.min, .min), (.max, .max), (-7, 12), (0, .min)] {
            #expect(HostRules.accept(try InputMessage.pointerMovement(dx: dx, dy: dy).bytes), "(\(dx), \(dy))")
        }
    }
}
