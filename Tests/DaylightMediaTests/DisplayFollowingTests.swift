import Foundation
import os
import Testing
@testable import DaylightMedia

struct DisplayFollowingTests {
    private let link = SyntheticTransport()
    private let clock = SyntheticClock()
    private let changes = OSAllocatedUnfairLock(initialState: [DesktopDisplays]())
    private let displays: DisplayFollowing
    private let options = [DesktopDisplay(id: 1, title: "Studio"), DesktopDisplay(id: 2, title: "Desk")]
    private var list: DesktopDisplays { DesktopDisplays(options: options, active: 1) }
    private var latest: DesktopDisplays? { changes.withLock { $0.last } }

    init() {
        displays = DisplayFollowing(link: link, now: clock.now)
    }

    private func follow() {
        displays.follow { [changes] update in changes.withLock { $0.append(update) } }
    }

    private func start() {
        follow()
        displays.receive(.list(list))
        #expect(displays.choose(2))
        #expect(link.inputPaused)
        #expect(link.sent == [DisplayMessage.request, DisplayMessage.select(2, serial: 1)])
        #expect(latest == DesktopDisplays(options: options, active: 1, switching: 2))
    }

    @Test func discoveryRequiresAListenerAndAnAnswer() {
        displays.receive(.list(list))
        displays.follow(nil)
        #expect(link.sent.isEmpty)
        follow()
        follow()
        #expect(link.sent == [DisplayMessage.request])
        #expect(latest == nil)
        #expect(!displays.choose(2))
        clock.advance(by: .seconds(30))
        #expect(displays.check(at: clock.now()))
        #expect(!link.inputPaused)
        displays.receive(.list(list))
        displays.receive(.list(list))
        #expect(changes.withLock { $0 } == [list])
        #expect(!displays.choose(1) && !displays.choose(3))
        #expect(link.sent.count == 1)
    }

    @Test(arguments: [false, true])
    func waitsForBothTheReplyAndARepairedFrameAcrossWrap(frameFirst: Bool) {
        displays.decoded(.max - 1)
        start()
        let result = DisplayMessage.result(id: 2, serial: 1, firstFrame: 0)
        displays.decoded(.max)
        if frameFirst { displays.decoded(1) } else { displays.receive(result) }
        #expect(latest?.switching == 2 && latest?.active == 1)
        #expect(link.inputPaused && link.sent.count == 2)
        if frameFirst { displays.receive(result) } else { displays.decoded(1) }
        #expect(latest == DesktopDisplays(options: options, active: 2))
        #expect(!link.inputPaused && link.sent.last == DisplayMessage.confirm(2, serial: 1))
        displays.receive(result)
        displays.decoded(2)
        #expect(link.sent.count == 3)
    }

    @Test func failureAllowsRetryWithoutAcceptingAnOldResult() {
        displays.decoded(12)
        start()
        #expect(!displays.choose(2))
        displays.receive(.result(id: 2, serial: 1, firstFrame: nil))
        #expect(latest == DesktopDisplays(options: options, active: 1, failed: 2))
        #expect(!link.inputPaused && link.sent.count == 2)
        #expect(displays.choose(2))
        #expect(link.inputPaused && latest?.failed == nil)
        #expect(link.sent.last == DisplayMessage.select(2, serial: 2))
        displays.receive(.result(id: 2, serial: 1, firstFrame: 13))
        displays.receive(.result(id: 1, serial: 2, firstFrame: 13))
        displays.receive(.result(id: 2, serial: 2, firstFrame: 12))
        displays.decoded(13)
        #expect(link.sent.count == 3 && link.inputPaused)
        displays.receive(.result(id: 2, serial: 2, firstFrame: 14))
        displays.receive(.result(id: 2, serial: 2, firstFrame: nil))
        #expect(link.inputPaused)
        displays.decoded(14)
        #expect(link.sent.last == DisplayMessage.confirm(2, serial: 2))
        #expect(latest == DesktopDisplays(options: options, active: 2))
    }

    @Test func aListCannotConfirmAChoiceOrSelectAnUnrequestedScreen() {
        start()
        let changed = DesktopDisplays(options: options, active: 2)
        displays.receive(.list(changed))
        displays.decoded(1)
        #expect(link.inputPaused && latest?.active == 1)
        displays.receive(.result(id: 2, serial: 1, firstFrame: 1))
        #expect(latest == changed && !link.inputPaused)
        displays.receive(.list(list))
        #expect(latest == changed)
        let remaining = DesktopDisplays(options: [options[1]], active: 2)
        displays.receive(.list(remaining))
        #expect(latest == remaining)
        #expect(!displays.choose(1))
    }

    @Test func removingTheRequestedScreenDuringWarmupPreventsRetry() {
        start()
        let remaining = DesktopDisplays(options: [options[0]], active: 1)
        displays.receive(.list(remaining))
        #expect(link.inputPaused)
        displays.receive(.result(id: 2, serial: 1, firstFrame: nil))
        #expect(latest == remaining && !link.inputPaused)
        #expect(!displays.choose(2))
    }

    @Test func detachingDoesNotAbortConfirmationAndStoppingPreventsAnyMore() {
        start()
        displays.follow(nil)
        displays.receive(.result(id: 2, serial: 1, firstFrame: 1))
        displays.decoded(1)
        #expect(latest?.switching == 2 && !link.inputPaused)
        follow()
        #expect(latest?.active == 2 && link.sent.count == 3)
        #expect(displays.choose(1))
        displays.receive(.result(id: 1, serial: 2, firstFrame: 2))
        displays.stop()
        displays.decoded(2)
        displays.receive(.list(list))
        displays.follow { _ in Issue.record("Called a listener after stop") }
        #expect(link.sent.count == 4 && latest?.switching == 1)
        #expect(!displays.choose(1))
    }

    @Test(arguments: [12, 14] as [UInt8]) func sendFailureKeepsInputOnAKnownScreen(kind: UInt8) {
        let link = SyntheticTransport(refusing: kind)
        let displays = DisplayFollowing(link: link, now: clock.now)
        displays.follow { _ in }
        displays.receive(.list(list))
        if kind == 12 {
            // No request left the device. Staying on the old screen is safe.
            #expect(!displays.choose(2))
            #expect(!link.inputPaused && displays.check(at: clock.now()))
        } else {
            // The host has switched but never got our acknowledgement.
            #expect(displays.choose(2))
            displays.receive(.result(id: 2, serial: 1, firstFrame: 1))
            displays.decoded(1)
            #expect(link.inputPaused && !displays.check(at: clock.now()))
        }
    }

    @Test func noLateReplyOrFrameCanUnlockInputAfterTimeout() {
        start()
        clock.advance(by: .seconds(8))
        displays.receive(.result(id: 2, serial: 1, firstFrame: 1))
        displays.decoded(1)
        displays.receive(.result(id: 2, serial: 1, firstFrame: nil))
        #expect(link.inputPaused && link.sent.count == 2)
        #expect(!displays.check(at: clock.now()))
    }
}
