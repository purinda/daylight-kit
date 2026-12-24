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

    @Test func anAppCanFollowThePointer() {
        let follow: (DesktopMedia) -> ((@Sendable (PointerPlace) -> Void)?) -> Void = DesktopMedia.followPointer
        let places = [PointerPlace.shown(x: 0.5, y: 0.5), .elsewhere]
        _ = (follow, places)
    }
}
