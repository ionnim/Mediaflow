#if os(iOS)
import Testing
import CoreGraphics
import Foundation
@testable import Mediaflow

@MainActor
struct PlayerTouchInputTests {
    @Test func leftHalfSkipsBackward() {
        #expect(PlayerTouchInput.skipDirection(forTapX: 449, width: 900) == -1)
    }

    @Test func midpointAndRightHalfSkipForward() {
        #expect(PlayerTouchInput.skipDirection(forTapX: 450, width: 900) == 1)
        #expect(PlayerTouchInput.skipDirection(forTapX: 451, width: 900) == 1)
    }

    @Test func zeroWidthDoesNotSkip() {
        #expect(PlayerTouchInput.skipDirection(forTapX: 0, width: 0) == nil)
    }

    @Test func volumeRequiresHorizontalDragAndStartsAtCurrentLevel() {
        func volume(_ dx: CGFloat, _ dy: CGFloat = 0, dragging: Bool = false) -> Float? {
            PlayerTouchInput.sliderVolume(from: 0.25, translation: CGSize(width: dx, height: dy),
                                          width: 100, dragging: dragging)
        }
        #expect(volume(0) == nil)
        #expect(volume(3) == nil)
        #expect(volume(8, 24) == nil)
        #expect(volume(25) == 0.5)
        #expect(volume(-50) == 0)
        #expect(volume(100) == 1)
        #expect(volume(0, dragging: true) == 0.25)
    }

    @Test func upwardDragRaisesLevel() {
        #expect(PlayerTouchInput.levelDelta(translationY: -100, height: 400) > 0)
    }

    @Test func downwardDragLowersLevel() {
        #expect(PlayerTouchInput.levelDelta(translationY: 100, height: 400) < 0)
    }

    @Test func pinchChangesPictureModeOnlyAfterMoving() {
        #expect(PlayerTouchInput.pictureMode(forPinchScale: 1.25) == .fill)
        #expect(PlayerTouchInput.pictureMode(forPinchScale: 0.8) == .original)
        #expect(PlayerTouchInput.pictureMode(forPinchScale: 1.04) == nil)
        #expect(PlayerTouchInput.pictureMode(forPinchScale: 0.96) == nil)
    }

    @Test func mobileTitlesUseOnlyTheNamesAndRespectSpoilerSettings() throws {
        let film = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"m1","Name":"A Film","Type":"Movie","ProductionYear":2025}"#.utf8))
        let episode = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"e1","Name":"The Pilot","Type":"Episode","SeriesName":"A Series","ParentIndexNumber":2,"IndexNumber":4}"#.utf8))
        #expect(PlayerTitleLines(item: film, includesMetadata: false).header == "A Film")
        #expect(PlayerTitleLines(item: film, includesMetadata: false).subtitle == nil)
        let episodeTitle = PlayerTitleLines(item: episode, includesMetadata: false)
        #expect(episodeTitle.header == "A Series")
        #expect(episodeTitle.subtitle == "The Pilot")

        var spoilerPolicy = SpoilerPolicy.disabled
        spoilerPolicy.hideEpisodes = true
        spoilerPolicy.hideEpisodeTitles = true
        let veiledTitle = PlayerTitleLines(item: episode, spoilerPolicy: spoilerPolicy, includesMetadata: false)
        #expect(veiledTitle.header == "A Series")
        #expect(veiledTitle.subtitle == nil)
    }

    @Test func freshProfileAndSavedControls() throws {
        let suite = "PlayerTouchInputTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scope = "server:user"
        let fresh = PlaybackPreferences(store: defaults, scope: scope)
        #expect(fresh.playerControls.visibleControls(in: .gestures).isEmpty)
        #expect(fresh.playerControls.visibleControls(in: .topBar) == [.airPlay])
        #expect(!fresh.playerControls.isVisible(.picture, in: .transport))
        #expect(!fresh.playerRotationLocked)
        #expect(!fresh.appliesRotationLock)
        #expect(fresh.skipSeconds(direction: -1) == 10)
        #expect(fresh.skipSeconds(direction: 1) == 10)
        #expect(fresh.showScrubPreview && fresh.preferServerTrickplay)

        fresh.preferServerTrickplay = false
        fresh.playerRotationLocked = true
        let migrated = PlaybackPreferences(store: defaults, scope: scope)
        #expect(migrated.appliesRotationLock)
        migrated.playerControls.setVisible(false, .rotationLock, in: .topBar)
        migrated.playerControls.setVisible(true, .childLock, in: .topBar)
        migrated.playerControls.setVisible(true, .picture, in: .transport)
        migrated.playerControls.setVisible(true, .brightnessSwipe, in: .gestures)
        migrated.playerControls.setVisible(true, .volumeSwipe, in: .gestures)

        let saved = PlaybackPreferences(store: defaults, scope: scope)
        #expect(!saved.preferServerTrickplay)
        #expect(saved.playerControls == migrated.playerControls)
        #expect(saved.playerRotationLocked)
        #expect(!saved.appliesRotationLock)
        #expect(saved.playerControls.restoringDefaults() == fresh.playerControls)
    }
}
#endif
