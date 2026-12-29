#if os(iOS)
import AetherEngine
import Testing
import CoreGraphics
import Foundation
@testable import Mediaflow

@MainActor
struct PlayerTouchInputTests {
    @Test func liveHoldLeavesTheChannelsPlaybackReserveIntact() {
        func allowed(behind: Double, ahead: Double, atEdge: Bool = false, delay: Double? = nil) -> Bool {
            PlayerViewModel.canAccelerateLive(phase: .playing, atEdge: atEdge, behindLive: behind,
                                             bufferedAhead: ahead, liveDelay: delay)
        }

        #expect(allowed(behind: 24, ahead: 8, delay: 10))
        #expect(!allowed(behind: 10, ahead: 8, delay: 10))
        #expect(!allowed(behind: 8, ahead: 6, atEdge: true))
        #expect(!allowed(behind: 24, ahead: 2))
        #expect(!allowed(behind: 24, ahead: 0))
        #expect(!allowed(behind: 0, ahead: 8))
        #expect(!allowed(behind: .infinity, ahead: 8))
        #expect(!allowed(behind: 24, ahead: .nan))
    }

    @Test func liveHoldRequiresAHealthyStreamEvenWhenTheClockStops() {
        #expect(PlayerViewModel.canAccelerateLive(phase: .paused, atEdge: false,
                                                 behindLive: 24, bufferedAhead: 8, liveDelay: nil))
        #expect(!PlayerViewModel.canAccelerateLive(phase: .rebuffering, atEdge: false,
                                                  behindLive: 24, bufferedAhead: 8, liveDelay: nil))
        #expect(!PlayerViewModel.canAccelerateLive(phase: .stalled(reconnecting: true), atEdge: false,
                                                  behindLive: 24, bufferedAhead: 8, liveDelay: nil))
    }

    @Test func resumePlayOverridesTheInheritedDetailAction() {
        let page = PlayMediaItemAction { _, _ in }
        let row = PlayMediaItemAction(source: .resumeRow) { _, _ in }
        let list = PlayMediaItemAction(source: .resumeList) { _, _ in }
        #expect(row != page)
        #expect(list != page)
        #expect(list != row)
        #expect(row == PlayMediaItemAction(source: .resumeRow) { _, _ in })
    }

    @Test func scrubFrameFollowsTheTouchAndStaysInsideTheRail() {
        for pad in [false, true] {
            for landscape in [false, true] {
                let rail = CGRect(x: 55, y: landscape ? 250 : 650, width: landscape ? 580 : 320, height: 44)
                func frame(_ x: CGFloat) -> CGRect {
                    PlayerTouchInput.previewFrame(rail: rail, fingerX: x, aspect: 16.0 / 9,
                                                  pad: pad, landscape: landscape, inlineClocks: landscape)
                }
                let center = frame(rail.midX)
                #expect(abs(center.midX - rail.midX) < 0.01)
                #expect(center.minY >= 56 && center.maxY < rail.minY)
                #expect(center.height > (landscape ? (pad ? 112 : 76) : (pad ? 150 : 110)))
                #expect(frame(-20).minX == rail.minX)
                #expect(abs(frame(rail.maxX + 20).maxX - rail.maxX) < 0.01)
                #expect(frame(rail.midX - 20).midX < center.midX)
            }
        }
    }

    @Test func resumePlaysOnlyConcreteTitlesAndUsesTheConfiguredVersionOrder() throws {
        func item(_ type: String, location: String = "FileSystem") throws -> JellyfinItem {
            try JSONDecoder().decode(JellyfinItem.self, from: Data(
                #"{"Id":"id","Type":"\#(type)","Name":"Title","LocationType":"\#(location)"}"#.utf8))
        }
        #expect(HomeResumeLaunch.canStart(try item("Movie")))
        #expect(HomeResumeLaunch.canStart(try item("Episode")))
        #expect(!HomeResumeLaunch.canStart(try item("Series")))
        #expect(!HomeResumeLaunch.canStart(try item("Episode", location: "Virtual")))
        let info = try JSONDecoder().decode(PlaybackInfoResponse.self, from: Data(#"""
        {"MediaSources":[
            {"Id":"sd","MediaStreams":[{"Type":"Video","Width":720,"Height":480,"Index":0}]},
            {"Id":"hd","MediaStreams":[{"Type":"Video","Width":1920,"Height":1080,"Index":0}]},
            {"Id":"tie","MediaStreams":[{"Type":"Video","Width":1920,"Height":1080,"Index":0}]}
        ]}
        """#.utf8))
        #expect(VersionSelection(order: .server).preferredSourceID(in: info) == "sd")
        #expect(VersionSelection(order: .quality).preferredSourceID(in: info) == "hd")
    }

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
            PlayerTouchInput.sliderFraction(from: 0.25, translation: CGSize(width: dx, height: dy),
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

        fresh.showScrubPreview = false
        fresh.preferServerTrickplay = false
        fresh.playerRotationLocked = true
        let migrated = PlaybackPreferences(store: defaults, scope: scope)
        #expect(migrated.appliesRotationLock)
        migrated.playerControls.setVisible(false, .rotationLock, in: .topBar)
        migrated.playerControls.setVisible(true, .childLock, in: .topBar)
        migrated.playerControls.setVisible(true, .picture, in: .transport)
        migrated.playerControls.setVisible(true, .brightnessSwipe, in: .gestures)
        migrated.playerControls.setVisible(true, .volumeSwipe, in: .gestures)
        migrated.playerControls.setVisible(false, .details, in: .transport)
        migrated.playerControls.setVisible(true, .musicRecognition, in: .transport)
        migrated.playerControls.setVisible(true, .playbackHaptics, in: .transport)

        let saved = PlaybackPreferences(store: defaults, scope: scope)
        #expect(!saved.showScrubPreview && !saved.preferServerTrickplay)
        #expect(saved.playerControls == migrated.playerControls)
        #expect(!saved.playerControls.isVisible(.details, in: .transport))
        #expect(saved.playerControls.isVisible(.musicRecognition, in: .transport))
        #expect(saved.playerControls.isVisible(.playbackHaptics, in: .transport))
        let other = PlaybackPreferences(store: defaults, scope: "server:other")
        #expect(other.showScrubPreview && other.preferServerTrickplay)
        #expect(other.playerControls.isVisible(.details, in: .transport))
        #expect(!other.playerControls.isVisible(.musicRecognition, in: .transport))
        #expect(!other.playerControls.isVisible(.playbackHaptics, in: .transport))
        #expect(saved.playerRotationLocked)
        #expect(!saved.appliesRotationLock)
        #expect(saved.playerControls.restoringDefaults() == fresh.playerControls)
    }
}
#endif
