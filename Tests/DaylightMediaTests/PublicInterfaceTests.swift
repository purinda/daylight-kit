import CoreVideo
import DaylightDirect
import DaylightMedia
import Testing

/// What an app can reach, without the access these tests otherwise have.
@Suite struct PublicInterfaceTests {
    @Test func anAppCanPlayADesktopAndShowItsPictures() {
        let play: (DirectSession, @escaping @Sendable (EndReason) -> Void) async throws(LaunchError) -> DesktopMedia
            = DesktopMedia.play
        let show: (DesktopMedia) -> ((@Sendable (DecodedPicture) -> Void)?) -> Void = DesktopMedia.show
        let pixels: (DecodedPicture) -> CVPixelBuffer = \.pixels
        _ = (play, show, pixels)
    }

    @Test func anAppCanPlayTheSound() {
        let sound: (DesktopMedia) -> MacSound? = \.sound
        let start: (MacSound) -> () -> Bool = MacSound.start
        let stop: (MacSound) -> () -> Void = MacSound.stop
        _ = (sound, start, stop)
    }

    @Test func anAppCanChooseADisplay() {
        let follow: (DesktopMedia) -> ((@Sendable (DesktopDisplays) -> Void)?) -> Void = DesktopMedia.followDisplays
        let choose: (DesktopMedia) -> (UInt8) -> Bool = DesktopMedia.chooseDisplay
        let state = DesktopDisplays(options: [DesktopDisplay(id: 1, title: "Studio")], active: 1)
        #expect(state.options.first?.id == state.active && state.switching == nil && state.failed == nil)
        #expect(DesktopDisplays.empty.options.isEmpty)
        _ = (follow, choose)
    }

    @Test func anAppCanFollowThePointer() {
        let follow: (DesktopMedia) -> ((@Sendable (PointerPlace) -> Void)?) -> Void = DesktopMedia.followPointer
        let places = [PointerPlace.shown(x: 0.5, y: 0.5), .elsewhere]
        _ = (follow, places)
    }
}
